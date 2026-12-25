import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

/// App-owned target resolution and dispatch for local direct sends. An open window that shows the
/// session always answers first. A loaded project without a window answers through its detached
/// host, and the target then carries that host's route number in `window_id`. Windows and hosts
/// draw from one allocator, so the two never collide. Nothing here loads a session or opens a window.
@MainActor
enum AgentsMapDirectSendRouting {
    typealias Wire = AgentsMapDirectSend

    static func resolve(_ lookup: Wire.Lookup, epoch: UUID) async -> Wire.Response {
        let request = Wire.Request.resolve(lookup)
        let windows = WindowStatesManager.shared
        guard !windows.isTerminating else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
        }
        var match: (WindowState, AgentTabSession)?
        for window in windows.allWindows where !window.isClosing && window.nsWindow != nil {
            let model = window.agentModeViewModel
            guard let workspaceManager = model.workspaceManager, workspaceManager.isInitialized,
                  workspaceManager.activeWorkspaceID != nil else { continue }
            do {
                guard let session = try model.authoritativeLiveSession(for: lookup.sessionID) else { continue }
                guard match == nil else {
                    return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .ambiguousTarget)
                }
                match = (window, session)
            } catch {
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .ambiguousTarget)
            }
        }
        guard let (window, session) = match else {
            switch await captureDetached(
                sessionID: lookup.sessionID, workspaceID: lookup.workspaceID, tabID: lookup.tabID, epoch: epoch
            ) {
            case let .failure(failure):
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
            case let .success(capture):
                if let (status, code) = AgentSessionResidentInput(runtime: capture.executor).refusal(for: capture.session) {
                    return AgentsMapDirectSendService.refusal(request, status: status, code: code)
                }
                return .resolve(status: .ready, target: capture.target, reason: nil)
            }
        }
        guard windows.agentsMapVisualWindow(withID: window.windowID) === window else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .ambiguousTarget)
        }
        guard lookup.tabID.map({ $0 == session.tabID }) != false else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetChanged)
        }
        guard lookup.workspaceID.map({ $0 == window.workspaceManager.activeWorkspaceID }) != false else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .workspaceNotActive)
        }
        switch capture(window: window, session: session, sessionID: lookup.sessionID, epoch: epoch) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(capture):
            if let (status, code) = window.agentModeViewModel.agentsMapResidentRefusal(capture.resident) {
                return AgentsMapDirectSendService.refusal(request, status: status, code: code)
            }
            return .resolve(status: .ready, target: capture.target, reason: nil)
        }
    }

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

    private static func capture(
        window: WindowState, session: AgentTabSession, sessionID: UUID, epoch: UUID
    ) -> Result<Capture, CaptureFailure> {
        let model = window.agentModeViewModel
        guard AgentModeViewModel.isMCPResidentAppOwned(session) else {
            return .failure(.init(.targetNotResident))
        }
        guard window.mcpServer.windowToolsEnabled else { return .failure(.init(.windowToolsDisabled)) }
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

    static func submit(
        id: UUID, expected: Wire.Target, text: String, metadata: AgentExternalInputMetadata
    ) async -> Wire.Response {
        let request = Wire.Request.submit(id: id, target: expected, text: text)
        let windows = WindowStatesManager.shared
        guard let window = windows.agentsMapVisualWindow(withID: expected.windowID) else {
            return await submitDetached(id: id, expected: expected, text: text, metadata: metadata)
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
            return windows.agentsMapVisualWindow(withID: expected.windowID) === window && window.mcpServer.windowToolsEnabled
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
        if route == .acpQueued || route == .claudeInterrupt || session.hasDirectFollowUps {
            guard windowIsCurrent(), let host = captured.writer.writer.currentCanonicalHost,
                  host === model.runtimeHost, host.scope.linkExecution === executor else {
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetChanged)
            }
            let capture = HostCapture(
                target: expected, session: session, host: host, executor: executor, endpoint: capturedEndpoint,
                writer: captured.writer, workspaceRevision: workspaceManager.domainWorkspaceRevisionsByID[expected.workspaceID]?.workingRevision ?? 0
            )
            return await submitOnHost(capture, id: id, text: text, metadata: metadata)
        }
        return await model.agentsMapSubmitResidentTask(
            captured.resident, incarnation: expected, requestID: id, text: text, writer: captured.writer,
            externalInputMetadata: metadata, windowIsCurrent: windowIsCurrent
        )
    }

    // MARK: - Host delivery

    private struct HostCapture {
        let target: Wire.Target
        let session: AgentTabSession
        let host: AgentSessionRuntimeHost
        let executor: AgentSessionLinkExecutionRuntime
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let writer: AgentSessionRuntimeStore.Command
        let workspaceRevision: UInt64
    }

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

    /// A window that picks the host up during a send answers with its live setting. A host that runs
    /// one saved session or child never had a window, so the windows open on its project answer for
    /// it. Without either, the setting its last window left behind stands.
    private static func toolsEnabled(on host: AgentSessionRuntimeHost) -> Bool {
        var owners = windows(on: host)
        if owners.isEmpty, let activation = host.workspaceActivation, activation.retainedCarrierSessionID != nil,
           let workspaceID = activation.key.owner.workspaceID
        {
            owners = WindowStatesManager.shared.allWindows.filter {
                !$0.isClosing && $0.workspaceManager.activeWorkspaceID == workspaceID
            }
        }
        guard !owners.isEmpty else { return host.workspaceActivation?.detachedWindowToolsEnabled == true }
        return owners.allSatisfy(\.mcpServer.windowToolsEnabled)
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
        id: UUID, expected: Wire.Target, text: String, metadata: AgentExternalInputMetadata
    ) async -> Wire.Response {
        let request = Wire.Request.submit(id: id, target: expected, text: text)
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
        return await submitOnHost(captured, id: id, text: text, metadata: metadata)
    }

    private static func submitOnHost(
        _ captured: HostCapture, id: UUID, text: String, metadata: AgentExternalInputMetadata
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
            writer: captured.writer, externalInputMetadata: metadata, context: context
        ) { [weak host = captured.host, weak session = captured.session] in
            guard let host, let session else { return false }
            return hostTargetIsCurrent(
                expected, endpoint: endpoint, session: session, host: host, workspaceRevision: workspaceRevision
            )
        }
    }
}
