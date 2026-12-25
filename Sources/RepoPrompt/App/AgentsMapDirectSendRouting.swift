import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

struct AgentsMapDirectSendRoutingBackend: AgentsMapDirectSendBackend {
    func resolve(_ lookup: AgentsMapDirectSend.Lookup, epoch: UUID) async -> AgentsMapDirectSend.Response {
        await AgentsMapDirectSendRouting.resolve(lookup, epoch: epoch)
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

/// App-owned target resolution and dispatch for local direct sends. An open window that shows the
/// session always answers first. A loaded project without a window answers through its detached
/// host, and the target then carries that host's route number in `window_id`. Windows and hosts
/// draw from one allocator, so the two never collide. Nothing here loads a session or opens a window.
@MainActor
enum AgentsMapDirectSendRouting {
    typealias Wire = AgentsMapDirectSend

    private struct CaptureFailure: Error {
        let code: Wire.Reason.Code
        init(_ code: Wire.Reason.Code) {
            self.code = code
        }
    }

    private struct Capture {
        let target: Wire.Target
        let resident: MCPResidentTarget
        let writer: AgentSessionRuntimeStore.Command
    }

    private struct HostCapture {
        let target: Wire.Target
        let session: AgentTabSession
        let host: AgentSessionRuntimeHost
        let executor: AgentSessionLinkExecutionRuntime
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let writer: AgentSessionRuntimeStore.Command
        let workspaceRevision: UInt64
    }

    private enum ResolvedSession {
        case windowed(WindowState, Capture)
        case detached(HostCapture)

        var target: Wire.Target {
            switch self {
            case let .windowed(_, capture): capture.target
            case let .detached(capture): capture.target
            }
        }

        var session: AgentTabSession {
            switch self {
            case let .windowed(_, capture): capture.resident.session
            case let .detached(capture): capture.session
            }
        }

        var writer: AgentSessionRuntimeStore.Command {
            switch self {
            case let .windowed(_, capture): capture.writer
            case let .detached(capture): capture.writer
            }
        }

        var scope: AgentSessionRuntimeStore.Scope {
            switch self {
            case let .windowed(window, _): window.agentModeViewModel.runtimeHost.scope
            case let .detached(capture): capture.host.scope
            }
        }

        var interactions: AgentSessionInteractionRuntime? {
            switch self {
            case let .windowed(window, _):
                window.agentModeViewModel.runtimeHost.scope.installedInteractions
                    ?? window.agentModeViewModel.interactionRuntime
            case let .detached(capture):
                capture.host.scope.installedInteractions
            }
        }
    }

    static func resolve(_ lookup: Wire.Lookup, epoch: UUID) async -> Wire.Response {
        let request = Wire.Request.resolve(lookup)
        switch await resolveSession(lookup: lookup, epoch: epoch) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(.windowed(window, capture)):
            if let (status, code) = window.agentModeViewModel.agentsMapResidentRefusal(capture.resident) {
                return AgentsMapDirectSendService.refusal(request, status: status, code: code)
            }
            return .resolve(status: .ready, target: capture.target, reason: nil)
        case let .success(.detached(capture)):
            if let (status, code) = AgentSessionResidentInput(runtime: capture.executor).refusal(for: capture.session) {
                return AgentsMapDirectSendService.refusal(request, status: status, code: code)
            }
            return .resolve(status: .ready, target: capture.target, reason: nil)
        }
    }

    static func pending(_ pendingTarget: Wire.PendingTarget, epoch: UUID) async -> Wire.Response {
        let request = Wire.Request.pending(pendingTarget)
        let resolved: ResolvedSession
        switch pendingTarget {
        case let .lookup(lookup):
            switch await resolveSession(lookup: lookup, epoch: epoch) {
            case let .failure(failure):
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
            case let .success(found):
                resolved = found
            }
        case let .target(expected):
            switch await resolveExactSession(expected: expected) {
            case let .failure(failure):
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
            case let .success(found):
                resolved = found
            }
        }
        if let interaction = pendingInteraction(for: resolved.session, scope: resolved.scope) {
            return .pending(status: .waiting, target: resolved.target, interaction: interaction, reason: nil)
        }
        return .pending(status: .none, target: resolved.target, interaction: nil, reason: nil)
    }

    static func submit(
        id: UUID,
        expected: Wire.Target,
        text: String,
        when: Wire.SubmitWhen? = nil,
        metadata: AgentExternalInputMetadata
    ) async -> Wire.Response {
        let request = Wire.Request.submit(id: id, target: expected, text: text, when: when)
        let windows = WindowStatesManager.shared
        guard let window = windows.agentsMapVisualWindow(withID: expected.windowID) else {
            return await submitDetached(id: id, expected: expected, text: text, when: when, metadata: metadata)
        }
        let model = window.agentModeViewModel
        guard let workspaceManager = model.workspaceManager, workspaceManager.isInitialized,
              workspaceManager.activeWorkspaceID == expected.workspaceID
        else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .workspaceNotActive)
        }
        let session: AgentTabSession
        do {
            guard let live = try model.authoritativeLiveSession(for: expected.sessionID) else {
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
            }
            session = live
        } catch {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .ambiguousTarget)
        }
        let captured: Capture
        switch capture(window: window, session: session, sessionID: expected.sessionID, epoch: expected.appEpoch) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(capture):
            captured = capture
        }
        guard captured.target == expected else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetChanged)
        }
        let capturedEndpoint = captured.resident.endpoint
        let windowIsCurrent = { [weak window, weak model, weak workspaceManager, weak session] in
            guard let window, let model, let workspaceManager, let session else { return false }
            return windows.agentsMapVisualWindow(withID: expected.windowID) === window && windowAllowsDirectSend(window)
                && model.workspaceManager === workspaceManager && ownsOpenTab(expected, in: workspaceManager)
                && model.runtimeHost.routeID == capturedEndpoint.windowID
                && model.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID) == capturedEndpoint
                && ((try? model.authoritativeLiveSession(for: expected.sessionID)) === session)
                && AgentModeViewModel.isMCPResidentAppOwned(session) && !session.bindingTransitionInProgress
                && session.persistentSessionBindingIdentity?.generation == expected.persistentBindingGeneration
                && String(session.bindingTransitionGeneration) == expected.bindingTransitionGeneration
                && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: expected.sessionID)
                && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: expected.sessionID)
        }
        // Prove the visual route at acceptance. Only queued input outlives that route, and
        // the host will read the canonical tab again before any provider write.
        let executor = model.linkExecutionRuntime
        let route = executor.agentSessionLinkManagedSteerRoute(for: session)
        let routesThroughHost = route == .acpQueued || route == .claudeInterrupt || session.hasDirectFollowUps
            || (when == .afterTurn && session.runState == .running)
        if routesThroughHost {
            guard windowIsCurrent(), let host = captured.writer.writer.currentCanonicalHost,
                  host === model.runtimeHost, host.scope.linkExecution === executor else {
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetChanged)
            }
            let capture = HostCapture(
                target: expected, session: session, host: host, executor: executor, endpoint: capturedEndpoint,
                writer: captured.writer, workspaceRevision: workspaceManager.domainWorkspaceRevisionsByID[expected.workspaceID]?.workingRevision ?? 0
            )
            return await submitOnHost(capture, id: id, text: text, when: when, metadata: metadata)
        }
        return await model.agentsMapSubmitResidentTask(
            captured.resident, incarnation: expected, requestID: id, text: text, when: when, writer: captured.writer,
            externalInputMetadata: metadata, windowIsCurrent: windowIsCurrent
        )
    }

    static func respond(
        id: UUID,
        expected: Wire.Target,
        interactionID: UUID,
        answer: Wire.RespondAnswer
    ) async -> Wire.Response {
        let request = Wire.Request.respond(id: id, target: expected, interactionID: interactionID, answer: answer)
        let resolved: ResolvedSession
        switch await resolveExactSession(expected: expected) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(found):
            resolved = found
        }
        let session = resolved.session
        let scope = resolved.scope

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
        guard let interactions = resolved.interactions else {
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
            guard resolved.writer.isCurrent, !hasManualApprovalBlocker(on: session) else {
                return AgentsMapDirectSendService.refusal(request, status: .needsApproval, code: .manualApprovalRequired)
            }
            do {
                guard try interactions.submitAskUserResponse(
                    command: resolved.writer,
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
            guard resolved.writer.isCurrent, !hasManualApprovalBlocker(on: session) else {
                return AgentsMapDirectSendService.refusal(request, status: .needsApproval, code: .manualApprovalRequired)
            }
            guard session.codexController != nil,
                  interactions.submitUserInputResponse(
                      command: resolved.writer,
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
        let resolved: ResolvedSession
        switch await resolveExactSession(expected: expected) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(found):
            resolved = found
        }
        let session = resolved.session
        guard session.runState.isActive else {
            return AgentsMapDirectSendService.refusal(request, status: .error, code: .notRunning)
        }
        guard currentTurnRequestID(for: session) == turnID else {
            return AgentsMapDirectSendService.refusal(request, status: .error, code: .turnChanged)
        }
        switch resolved {
        case let .windowed(window, _):
            await window.agentModeViewModel.cancelAgentRun(
                tabID: session.tabID, completion: .terminalPublished, origin: .explicitStop
            )
        case let .detached(capture):
            guard let execution = capture.host.scope.execution else {
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
            }
            await execution.cancelRun(
                tabID: session.tabID,
                session: session,
                intent: .userStop,
                completion: .terminalPublished,
                origin: .explicitStop
            )
        }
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
        let request = Wire.Request.create(id: id, workspaceID: workspaceID, text: text)
        let windows = WindowStatesManager.shared
        guard !windows.isTerminating else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
        }

        let matchingWindows = windows.allWindows.filter {
            !$0.isClosing && $0.nsWindow != nil && $0.workspaceManager.isInitialized
                && $0.workspaceManager.activeWorkspaceID == workspaceID
        }
        if !matchingWindows.isEmpty {
            guard matchingWindows.allSatisfy(Self.windowAllowsDirectSend) else {
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .windowToolsDisabled)
            }
            let window = matchingWindows[0]
            let model = window.agentModeViewModel
            let createdTarget: AgentModeViewModel.MCPSessionTarget
            do {
                createdTarget = try await model.mcpResolveOrCreateSessionTarget(
                    tabID: nil,
                    sessionID: nil,
                    createIfNeeded: true,
                    sessionName: nil,
                    expectedWorkspaceID: workspaceID,
                    creationKind: .human,
                    purpose: .remoteCommand
                )
            } catch {
                return AgentsMapDirectSendService.refusal(request, status: .error, code: .persistenceFailed)
            }
            guard await model.commitConfiguredSessionCreation(target: createdTarget),
                  let sessionID = createdTarget.sessionID,
                  let session = try? model.authoritativeLiveSession(for: sessionID)
            else {
                _ = await model.mcpDiscardSessionTarget(createdTarget)
                return AgentsMapDirectSendService.refusal(request, status: .error, code: .persistenceFailed)
            }
            let captured: Capture
            switch capture(window: window, session: session, sessionID: sessionID, epoch: epoch) {
            case let .failure(failure):
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
            case let .success(found):
                captured = found
            }
            let capturedEndpoint = captured.resident.endpoint
            return await model.agentsMapSubmitResidentTask(
                captured.resident,
                incarnation: captured.target,
                requestID: id,
                text: text,
                when: nil,
                writer: captured.writer,
                externalInputMetadata: metadata
            ) { [weak window, weak model, weak workspaceManager = model.workspaceManager, weak session] in
                guard let window, let model, let workspaceManager, let session else { return false }
                return windows.agentsMapVisualWindow(withID: captured.target.windowID) === window
                    && windowAllowsDirectSend(window)
                    && model.workspaceManager === workspaceManager
                    && ownsOpenTab(captured.target, in: workspaceManager)
                    && model.runtimeHost.routeID == capturedEndpoint.windowID
                    && model.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID) == capturedEndpoint
                    && ((try? model.authoritativeLiveSession(for: sessionID)) === session)
                    && AgentModeViewModel.isMCPResidentAppOwned(session) && !session.bindingTransitionInProgress
                    && session.persistentSessionBindingIdentity?.generation == captured.target.persistentBindingGeneration
                    && String(session.bindingTransitionGeneration) == captured.target.bindingTransitionGeneration
                    && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID)
                    && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
            }
        }

        return await createDetached(id: id, workspaceID: workspaceID, text: text, metadata: metadata, epoch: epoch)
    }

    // MARK: - Windowed & detached resolution

    private static func resolveSession(lookup: Wire.Lookup, epoch: UUID) async -> Result<ResolvedSession, CaptureFailure> {
        let windows = WindowStatesManager.shared
        guard !windows.isTerminating else {
            return .failure(.init(.targetUnavailable))
        }
        var match: (WindowState, AgentTabSession)?
        for window in windows.allWindows where !window.isClosing && window.nsWindow != nil {
            let model = window.agentModeViewModel
            guard let workspaceManager = model.workspaceManager, workspaceManager.isInitialized,
                  workspaceManager.activeWorkspaceID != nil else { continue }
            do {
                guard let session = try model.authoritativeLiveSession(for: lookup.sessionID) else { continue }
                guard match == nil else {
                    return .failure(.init(.ambiguousTarget))
                }
                match = (window, session)
            } catch {
                return .failure(.init(.ambiguousTarget))
            }
        }
        guard let (window, session) = match else {
            return await captureDetached(
                sessionID: lookup.sessionID, workspaceID: lookup.workspaceID, tabID: lookup.tabID, epoch: epoch
            ).map(ResolvedSession.detached)
        }
        guard windows.agentsMapVisualWindow(withID: window.windowID) === window else {
            return .failure(.init(.ambiguousTarget))
        }
        guard lookup.tabID.map({ $0 == session.tabID }) != false else {
            return .failure(.init(.targetChanged))
        }
        guard lookup.workspaceID.map({ $0 == window.workspaceManager.activeWorkspaceID }) != false else {
            return .failure(.init(.workspaceNotActive))
        }
        return capture(window: window, session: session, sessionID: lookup.sessionID, epoch: epoch)
            .map { .windowed(window, $0) }
    }

    private static func resolveExactSession(expected: Wire.Target) async -> Result<ResolvedSession, CaptureFailure> {
        let windows = WindowStatesManager.shared
        guard !windows.isTerminating else { return .failure(.init(.targetUnavailable)) }
        if let window = windows.agentsMapVisualWindow(withID: expected.windowID) {
            let model = window.agentModeViewModel
            guard let workspaceManager = model.workspaceManager, workspaceManager.isInitialized,
                  workspaceManager.activeWorkspaceID == expected.workspaceID
            else {
                return .failure(.init(.workspaceNotActive))
            }
            let session: AgentTabSession
            do {
                guard let live = try model.authoritativeLiveSession(for: expected.sessionID) else {
                    return .failure(.init(.targetUnavailable))
                }
                session = live
            } catch {
                return .failure(.init(.ambiguousTarget))
            }
            switch capture(window: window, session: session, sessionID: expected.sessionID, epoch: expected.appEpoch) {
            case let .failure(failure):
                return .failure(failure)
            case let .success(captured):
                guard captured.target == expected else { return .failure(.init(.targetChanged)) }
                return .success(.windowed(window, captured))
            }
        }
        switch await captureDetached(
            sessionID: expected.sessionID, workspaceID: expected.workspaceID, tabID: expected.tabID, epoch: expected.appEpoch
        ) {
        case let .failure(failure):
            return .failure(failure)
        case let .success(captured):
            guard captured.target == expected else { return .failure(.init(.targetChanged)) }
            return .success(.detached(captured))
        }
    }

    /// A writer may outlive a tab. Count physical claims, including stashes and same-ID
    /// duplicates, every time an already resolved target crosses a dispatch boundary.
    private static func ownsOpenTab(_ target: Wire.Target, in manager: WorkspaceManagerViewModel) -> Bool {
        guard manager.isInitialized, manager.activeWorkspaceID == target.workspaceID,
              let owner = manager.composeTabCarrierWorkspace(workspaceID: target.workspaceID),
              !owner.workspace.composeTabsDecodeWasLossy
        else { return false }
        let claims = manager.sessionCarriers(sessionIDs: [target.sessionID], tabIDs: [target.tabID])
        guard claims.count == 1, let claim = claims.first else { return false }
        return claim.stashedTabID == nil && claim.workspaceID == target.workspaceID
            && claim.tab.id == target.tabID && claim.tab.activeAgentSessionID == target.sessionID
    }

    private static func windowAllowsDirectSend(_ window: WindowState) -> Bool {
        !window.mcpServer.windowToolsExplicitlyDisabled
    }

    private static func capture(
        window: WindowState, session: AgentTabSession, sessionID: UUID, epoch: UUID
    ) -> Result<Capture, CaptureFailure> {
        let model = window.agentModeViewModel
        guard AgentModeViewModel.isMCPResidentAppOwned(session) else {
            return .failure(.init(.targetNotResident))
        }
        guard windowAllowsDirectSend(window) else { return .failure(.init(.windowToolsDisabled)) }
        guard let resident = try? model.mcpResidentTarget(
            sessionID: sessionID, requiringLoadedState: true, exactVisualWindow: window, knownSession: session
        ), let generation = resident.endpoint.persistentBindingGeneration,
        let writer = model.agentsMapResidentWriter(resident) else {
            return .failure(.init(.targetUnavailable))
        }
        let endpoint = resident.endpoint
        guard endpoint.windowID == model.runtimeHost.routeID,
              let target = try? Wire.Target(
                  windowID: window.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
                  sessionID: endpoint.sessionID, appEpoch: epoch, persistentBindingGeneration: generation,
                  bindingTransitionGeneration: endpoint.bindingTransitionGeneration
              ) else { return .failure(.init(.targetChanged)) }
        guard let manager = model.workspaceManager, ownsOpenTab(target, in: manager) else {
            return .failure(.init(.targetChanged))
        }
        return .success(Capture(target: target, resident: resident, writer: writer))
    }

    // MARK: - Pending interaction projection & safety boundary

    private static func currentTurnRequestID(for session: AgentTabSession) -> UUID? {
        session.items.last(where: { $0.kind == .user })?.id ?? session.transcript.turns.last?.request?.id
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
            let text = (promptText?.isEmpty == false ? promptText : nil) ?? interaction.title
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
                    text: interaction.prompt ?? interaction.title,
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
                firstField?.prompt ?? interaction.prompt ?? interaction.title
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
            return .init(
                id: interaction.id,
                kind: .question,
                text: firstField?.prompt ?? interaction.prompt ?? interaction.title,
                freeText: firstField?.allowsCustom ?? firstField?.allowsOther ?? false,
                multiple: firstField?.allowsMultiple ?? false,
                options: (firstField?.options ?? []).map {
                    .init(id: $0.label, label: $0.label, description: $0.description)
                }
            )
        }
    }

    // MARK: - Loaded project without a window

    private static func captureDetached(
        sessionID: UUID, workspaceID: UUID?, tabID: UUID?, epoch: UUID
    ) async -> Result<HostCapture, CaptureFailure> {
        guard !WindowStatesManager.shared.isTerminating else { return .failure(.init(.targetUnavailable)) }
        let host: AgentSessionRuntimeHost
        let session: AgentTabSession
        switch RemoteDetachedCanonicalHostResolver.resolveWriter(sessionID: sessionID) {
        case .conflicting: return .failure(.init(.ambiguousTarget))
        case .absent: return .failure(.init(.targetUnavailable))
        case let .found(resolved):
            // A window between projects has dropped its presenters but still owns this host.
            guard windows(on: resolved.host).isEmpty else { return .failure(.init(.targetUnavailable)) }
            guard workspaceID.map({ $0 == resolved.workspaceID }) != false else {
                return .failure(.init(.workspaceNotActive))
            }
            host = resolved.host
            session = resolved.session
        }
        guard tabID.map({ $0 == session.tabID }) != false else { return .failure(.init(.targetChanged)) }
        guard AgentModeViewModel.isMCPResidentAppOwned(session) else { return .failure(.init(.targetNotResident)) }
        guard toolsEnabled(on: host) else { return .failure(.init(.windowToolsDisabled)) }
        guard session.permitsBoundOperationAndSave, let activation = host.workspaceActivation,
              let executor = host.scope.linkExecution,
              let endpoint = executor.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              endpoint.sessionID == sessionID, endpoint.windowID == host.routeID,
              let generation = endpoint.persistentBindingGeneration,
              let writer = executor.admit(endpoint: endpoint), writer.writer.session === session
        else { return .failure(.init(.targetUnavailable)) }
        guard let target = try? Wire.Target(
            windowID: host.routeID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: sessionID, appEpoch: epoch, persistentBindingGeneration: generation,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration
        ) else { return .failure(.init(.targetChanged)) }
        guard let carrier = await activation.authority.agentCarrierPlacement(
            .init(workspaceID: target.workspaceID, contextID: target.tabID), sessionID: sessionID
        ), carrier.placement != .absent else { return .failure(.init(.targetChanged)) }
        guard carrier.placement == .openTab else { return .failure(.init(.ambiguousTarget)) }
        // The canonical read suspended, so the live target must still be the one it described.
        guard writer.isCurrent, hostTargetIsCurrent(
            target, endpoint: endpoint, session: session, host: host, workspaceRevision: carrier.workspaceRevision
        ) else { return .failure(.init(.targetChanged)) }
        return .success(HostCapture(
            target: target, session: session, host: host, executor: executor, endpoint: endpoint,
            writer: writer, workspaceRevision: carrier.workspaceRevision
        ))
    }

    private static func windows(on host: AgentSessionRuntimeHost) -> [WindowState] {
        WindowStatesManager.shared.allWindows.filter { !$0.isClosing && $0.agentModeViewModel.runtimeHost === host }
    }

    /// A window that picks the host up during a send answers with whether MCP window tools were
    /// explicitly disabled. A host that runs one saved session or child checks any open windows
    /// on its project. Without any open window, direct sends remain allowed unless a departing
    /// window explicitly disabled MCP window tools.
    private static func toolsEnabled(on host: AgentSessionRuntimeHost) -> Bool {
        var owners = windows(on: host)
        if owners.isEmpty, let activation = host.workspaceActivation, activation.retainedCarrierSessionID != nil,
           let workspaceID = activation.key.owner.workspaceID
        {
            owners = WindowStatesManager.shared.allWindows.filter {
                !$0.isClosing && $0.workspaceManager.activeWorkspaceID == workspaceID
            }
        }
        guard !owners.isEmpty else { return host.workspaceActivation?.detachedWindowToolsEnabled != false }
        return owners.allSatisfy(Self.windowAllowsDirectSend)
    }

    /// Final synchronous fence. The admitted writer keeps its host when a window opens on it
    /// mid-send, so a new presenter alone does not withdraw an accepted message.
    private static func hostTargetIsCurrent(
        _ target: Wire.Target, endpoint: DomainAgentSessionLinkEndpointIdentity, session: AgentTabSession,
        host: AgentSessionRuntimeHost, workspaceRevision: UInt64
    ) -> Bool {
        guard !WindowStatesManager.shared.isTerminating,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                  sessionID: target.sessionID, expectedWorkspaceID: target.workspaceID
              ), writer.session === session, writer.currentCanonicalHost === host
        else { return false }
        // A presenter can see a tab close before the canonical document is published.
        if let window = WindowStatesManager.shared.agentsMapVisualWindow(withID: target.windowID),
           window.agentModeViewModel.runtimeHost === host, !ownsOpenTab(target, in: window.workspaceManager) { return false }
        return toolsEnabled(on: host)
            && host.workspaceActivation?.stillCarriesOpenTab(
                tabID: target.tabID, sessionID: target.sessionID, provenAt: workspaceRevision
            ) == true
            && host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID) == endpoint
            && AgentModeViewModel.isMCPResidentAppOwned(session) && !session.bindingTransitionInProgress
            && session.persistentSessionBindingIdentity?.generation == target.persistentBindingGeneration
            && String(session.bindingTransitionGeneration) == target.bindingTransitionGeneration
            && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: target.sessionID)
            && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: target.sessionID)
    }

    private static func submitDetached(
        id: UUID,
        expected: Wire.Target,
        text: String,
        when: Wire.SubmitWhen? = nil,
        metadata: AgentExternalInputMetadata
    ) async -> Wire.Response {
        let request = Wire.Request.submit(id: id, target: expected, text: text, when: when)
        let captured: HostCapture
        switch await captureDetached(
            sessionID: expected.sessionID, workspaceID: expected.workspaceID, tabID: expected.tabID, epoch: expected.appEpoch
        ) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(capture): captured = capture
        }
        guard captured.target == expected else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetChanged)
        }
        return await submitOnHost(captured, id: id, text: text, when: when, metadata: metadata)
    }

    private static func submitOnHost(
        _ captured: HostCapture,
        id: UUID,
        text: String,
        when: Wire.SubmitWhen?,
        metadata: AgentExternalInputMetadata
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
            // With every window closed nothing republishes tab changes to the host, so ask the
            // canonical workspace again after each save or queue wait.
            revalidate: { [weak host = captured.host] in
                guard let authority = host?.workspaceActivation?.authority else { return false }
                return await authority.agentCarrierPlacement(
                    .init(workspaceID: expected.workspaceID, contextID: expected.tabID), sessionID: expected.sessionID
                )?.placement == .openTab
            }
        )
        return await AgentSessionResidentInput(runtime: captured.executor).submitDirectSend(
            session: captured.session, endpoint: endpoint, incarnation: expected, requestID: id, text: text,
            when: when, writer: captured.writer, externalInputMetadata: metadata, context: context
        ) { [weak host = captured.host, weak session = captured.session] in
            guard let host, let session else { return false }
            return hostTargetIsCurrent(
                expected, endpoint: endpoint, session: session, host: host, workspaceRevision: workspaceRevision
            )
        }
    }

    private static func createDetached(
        id: UUID,
        workspaceID: UUID,
        text: String,
        metadata: AgentExternalInputMetadata,
        epoch: UUID
    ) async -> Wire.Response {
        let request = Wire.Request.create(id: id, workspaceID: workspaceID, text: text)
        let detachedHost = AgentSessionRuntimeStore.shared.retainedExecutionHosts.first { host in
            host.route.identity.kind == .independent
                && !host.route.isClosing
                && !host.scope.isRetiring
                && host.workspaceActivation?.isCurrent == true
                && host.workspaceActivation?.retainedCarrierSessionID == nil
                && host.workspaceActivation?.key.owner.workspaceID == workspaceID
                && windows(on: host).isEmpty
        }
        guard let host = detachedHost,
              let activation = host.workspaceActivation,
              let workspace = activation.workspaceLease?.snapshot
        else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .workspaceNotActive)
        }
        guard toolsEnabled(on: host) else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .windowToolsDisabled)
        }
        func ownsDestination() -> Bool {
            activation.owns(scope: host.scope, route: host.route) && !host.scope.isRetiring && !Task.isCancelled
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
                name: nil,
                connectionID: nil,
                validateSource: {
                    guard ownsDestination(),
                          let current = await activation.authority.canonicalWorkspaceSnapshot(workspaceID)
                    else { return false }
                    return matchesPlacement(current)
                },
                sourceIsCurrent: ownsDestination,
                provesSource: matchesPlacement
            )
        } catch {
            return AgentsMapDirectSendService.refusal(request, status: .error, code: .persistenceFailed)
        }
        if let models = activation.modelAvailability {
            let normalized = AgentModelCatalog.normalizeSelection(agentRaw: nil, modelRaw: nil, availability: models)
            let session = created.command.writer.session
            session.selectedAgent = normalized.agent
            session.selectedModelRaw = normalized.modelRaw
        }
        let committedCommand: AgentSessionRuntimeStore.Command
        do {
            committedCommand = try await created.commitConfiguredCreation()
        } catch {
            await created.discardIfProvisional()
            return AgentsMapDirectSendService.refusal(request, status: .error, code: .persistenceFailed)
        }
        let sessionID = committedCommand.identity.sessionID
        let tabID = committedCommand.writer.session.tabID
        switch await captureDetached(sessionID: sessionID, workspaceID: workspaceID, tabID: tabID, epoch: epoch) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(captured):
            return await submitOnHost(captured, id: id, text: text, when: nil, metadata: metadata)
        }
    }
}
