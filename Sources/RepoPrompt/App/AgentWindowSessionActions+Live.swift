import Foundation
import RepoPromptAgentRuntime

extension AgentWindowSessionActions {
    static func live(_ identity: AgentSessionRuntimeStore.WriterIdentity, tabID: UUID) -> Self? {
        let directory = AgentSessionRuntimeStore.shared.directory
        directory.flushPendingBatch()
        guard let entry = directory.snapshot.uniqueEntry(
            forSessionID: identity.sessionID,
            workspaceID: identity.workspaceID
        ),
            entry.writerIdentity == identity,
            (entry.bindingTabID ?? entry.tabID) == tabID
        else { return nil }

        var seenWindows: Set<ObjectIdentifier> = []
        var presentingWindow: WindowState?
        for window in WindowStatesManager.shared.allWindows where !window.isClosing && seenWindows.insert(ObjectIdentifier(window)).inserted {
            let vm = window.agentModeViewModel
            let manager = window.workspaceManager
            if vm.ownerValidatedSessionIndex[identity.sessionID] != nil,
               let activeWorkspaceID = manager.activeWorkspaceID,
               activeWorkspaceID != identity.workspaceID
            {
                return nil
            }
            let carriers = manager.sessionCarriers(sessionIDs: [identity.sessionID])
            if carriers.count > 1 || carriers.contains(where: { $0.workspaceID != identity.workspaceID }) {
                return nil
            }
            if vm.runtimeSessionStore.id == identity.scopeID {
                guard manager.activeWorkspaceID == identity.workspaceID,
                      !vm.isAwaitingWorkspaceAdoption,
                      carriers.contains(where: {
                          $0.stashedTabID == nil
                              && $0.workspaceID == identity.workspaceID
                              && $0.tab.id == tabID
                              && $0.tab.activeAgentSessionID == identity.sessionID
                      }),
                      presentingWindow == nil
                else { return nil }
                presentingWindow = window
            }
        }

        if let window = presentingWindow {
            let windowID = window.windowID
            return Self(
                submit: { text, peerInput in
                    await AgentMCPCanonicalSessionResolver.submitPresentedWindowTurn(
                        window: window,
                        identity: identity,
                        tabID: tabID,
                        text: text,
                        peerInput: peerInput
                    )
                },
                stop: { target in
                    await AgentMCPCanonicalSessionResolver.cancelPresentedWindowRun(
                        window: window,
                        identity: identity,
                        tabID: tabID,
                        target: target
                    )
                },
                reveal: {
                    _ = await AppDeepLinkRouter.shared.route(agentSession: .init(
                        windowID: windowID, workspaceID: identity.workspaceID,
                        tabID: tabID, sessionID: identity.sessionID
                    ))
                }
            )
        }

        guard entry.isRetainedChild else { return nil }
        return Self(
            submit: { text, peerInput in
                await AgentMCPCanonicalSessionResolver.submitRetainedHeadlessTurn(
                    identity: identity,
                    tabID: tabID,
                    text: text,
                    peerInput: peerInput
                )
            },
            stop: { target in
                await AgentMCPCanonicalSessionResolver.cancelRetainedHeadlessRun(
                    identity: identity,
                    tabID: tabID,
                    target: target
                )
            },
            reveal: nil
        )
    }
}

@MainActor
enum AgentSharedSessionRouter {
    static func route(
        window: WindowState, route: AgentSessionDeepLinkRoute,
        validatedWorkspace: WorkspaceModel, canReadRunningTranscript: Bool
    ) async -> AgentSessionRouteResult {
        let workspaceManager = window.workspaceManager
        let departure = workspaceManager.activeWorkspaceID
        func canNavigate() -> Bool {
            !Task.isCancelled && !window.isClosing && !window.hasUnfinishedRestoreExecution && workspaceManager.isInitialized
                && !workspaceManager.isSwitchingWorkspace && workspaceManager.activeWorkspaceSwitch == nil
        }
        guard canNavigate(), validatedWorkspace.id == route.workspaceID else { return .workspaceUnavailable }
        let workspace = departure == route.workspaceID ? workspaceManager.activeWorkspace : validatedWorkspace
        guard let workspace, workspace.id == route.workspaceID,
              !workspace.composeTabsDecodeWasLossy else { return .workspaceUnavailable }
        guard AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: workspace) else { return .tabUnavailable }

        if let shared = await routeIfEligible(
            window: window, route: route, workspace: workspace, departureWorkspaceID: departure,
            canReadRunningTranscript: canReadRunningTranscript, canNavigate: canNavigate
        ) { return shared }

        window.focusWindowIfPossible()
        guard canNavigate(), workspaceManager.activeWorkspaceID == departure else { return .workspaceUnavailable }
        if departure != route.workspaceID {
            let switchResult = await window.requestAgentDeepLinkWorkspaceSwitch(to: workspace)
            if !switchResult.didSwitch {
                return .workspaceSwitchBlocked(switchResult.message)
            }
        }

        guard canNavigate(), workspaceManager.activeWorkspaceID == route.workspaceID else { return .workspaceUnavailable }
        // A pending question cannot wait for its own run to finish before the user can answer it.
        if departure != route.workspaceID, route.interactionID != nil,
           let active = workspaceManager.activeWorkspace,
           let shared = await routeIfEligible(
               window: window, route: route, workspace: active, departureWorkspaceID: active.id,
               canReadRunningTranscript: false, canNavigate: canNavigate
           ) { return shared }
        let result = await window.navigateAgentDeepLinkTab(
            route.tabID, sessionID: route.sessionID, workspaceID: route.workspaceID,
            onDeferredSuccess: { [weak window] in window?.finishAgentRoutePresentation(route) }
        )
        guard result == .routed else { return result }
        guard canNavigate(), let activeWorkspace = workspaceManager.activeWorkspace,
              activeWorkspace.id == route.workspaceID else { return .workspaceUnavailable }
        guard AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: activeWorkspace) else { return .tabUnavailable }
        window.finishAgentRoutePresentation(route)
        return .routed
    }

    private static func routeIfEligible(
        window: WindowState,
        route: AgentSessionDeepLinkRoute,
        workspace: WorkspaceModel,
        departureWorkspaceID: UUID?,
        canReadRunningTranscript: Bool,
        canNavigate: () -> Bool
    ) async -> AgentSessionRouteResult? {
        let vm = window.agentModeViewModel
        if departureWorkspaceID == route.workspaceID {
            if let adoption = vm.workspaceAdoption, adoption.result == nil {
                window.focusWindowIfPossible()
                _ = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: route.workspaceID)
            }
            guard canNavigate(), window.workspaceManager.activeWorkspaceID == route.workspaceID else {
                return .workspaceUnavailable
            }
            if let sessionID = route.sessionID ?? window.workspaceManager.activeAgentSessionID(forTabID: route.tabID),
               AgentWindowSessionProjection.canPresent(vm, tabID: route.tabID, expectedSessionID: sessionID)
            {
                window.focusWindowIfPossible()
                if window.promptManager.activeComposeTabID != route.tabID {
                    await window.promptManager.switchComposeTab(route.tabID)
                } else if vm.ui.sharedSession.current?.sessionID != sessionID || vm.ui.sharedSession.current?.isCurrent() != true {
                    _ = vm.presentSharedSessionIfNeeded(tabID: route.tabID)
                }
                if let projection = vm.ui.sharedSession.current,
                   projection.tabID == route.tabID,
                   projection.sessionID == sessionID
                {
                    await projection.transcript.awaitInitialRefreshIfNeeded()
                }
                if !Task.isCancelled, canNavigate(), window.workspaceManager.activeWorkspaceID == route.workspaceID,
                   window.promptManager.activeComposeTabID == route.tabID,
                   let projection = vm.ui.sharedSession.current, projection.tabID == route.tabID,
                   projection.sessionID == sessionID, projection.isCurrent(), projection.transcript.snapshot != nil,
                   (!projection.isRetainedSession && route.interactionID == nil) || projection.hasInteractiveRoute
                {
                    window.finishAgentRoutePresentation(route)
                    return .routed
                }
                return .tabUnavailable
            }
        }
        if canReadRunningTranscript, route.interactionID == nil,
           vm.presentRunningSessionTranscript(tabID: route.tabID, expectedSessionID: route.sessionID, in: workspace),
           let transcript = vm.ui.runningSessionTranscript.transcript
        {
            await transcript.awaitInitialRefreshIfNeeded()
            guard vm.ui.runningSessionTranscript.transcript === transcript else { return .tabUnavailable }
            guard !Task.isCancelled, canNavigate(), transcript.snapshot != nil else {
                vm.ui.runningSessionTranscript.transcript = nil
                return .tabUnavailable
            }
            window.focusWindowIfPossible()
            return .routed
        }
        return nil
    }
}

extension AgentSessionCarrierResolver.RuntimeOwner {
    /// Entry for sibling windows. The existing composer
    /// transaction performs admission and owns the claim through acknowledgement.
    func submitHumanTurn(
        _ text: String, draftOrigin: AgentComposerSubmitAttempt.DraftOrigin, peerInput: (any AgentPeerComposerInput)? = nil
    ) async -> AgentModeViewModel.UserTurnSubmissionResult {
        guard !Task.isCancelled, SessionAdminWindows.isCurrent(self) else {
            return .blocked(message: "The session changed before Send.")
        }
        return await W25AppHostMainActorBridge.submitHumanTurnOnViewModel(
            window: location.window,
            tabID: session.tabID,
            session: session,
            text: text,
            draftOrigin: draftOrigin,
            peerInput: peerInput
        )
    }

    func cancelHumanRun(target: AgentRunCancelTarget) async -> Bool {
        guard !Task.isCancelled, SessionAdminWindows.isCurrent(self) else { return false }
        guard target == AgentSharedTurnTarget(session).cancellation else { return false }
        return await W25AppHostMainActorBridge.cancelHumanRunOnViewModel(
            window: location.window,
            target: target
        )
    }
}
