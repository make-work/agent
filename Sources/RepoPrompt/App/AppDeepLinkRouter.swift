import AppKit
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptWorkspaceCore

@MainActor
final class AppDeepLinkRouter {
    private struct WorkspaceCandidateRepresentation {
        enum Source {
            case authority
            case pendingPersistentPublication(PendingPersistentWorkspacePublication)
            case ephemeralLiveWindow
        }

        let workspace: WorkspaceModel
        let targetWindow: WindowState
        let source: Source
    }

    static let shared = AppDeepLinkRouter()

    private let windowStatesManager: WindowStatesManager
    private let workspaceStore: DomainWorkspaceStore?
    private let oversightPreview: (@MainActor ([AgentOversightDeepLinkOperation]) async -> Void)?
    private lazy var oversightConfirmation = AppOversightConfirmation(manager: windowStatesManager)

    private init() {
        windowStatesManager = WindowStatesManager.shared
        workspaceStore = nil
        oversightPreview = nil
    }

    init(
        windowStatesManager: WindowStatesManager,
        workspaceStore: DomainWorkspaceStore? = nil,
        oversightPreview: (@MainActor ([AgentOversightDeepLinkOperation]) async -> Void)? = nil
    ) {
        self.windowStatesManager = windowStatesManager
        self.workspaceStore = workspaceStore
        self.oversightPreview = oversightPreview
    }

    func route(url: URL) async {
        await route(url: url, preferredLegacyWindow: nil)
    }

    func route(url: URL, preferredLegacyWindow: WindowState?, trace: WorkspaceRevealTrace? = nil, revealed: WindowState? = nil) async {
        switch AppDeepLinkRoute.parse(url: url) {
        case let .route(.legacyURL(legacyURL)):
            await routeLegacyURL(legacyURL, preferredWindow: preferredLegacyWindow)
        case let .route(.agentSession(route)):
            await routeAgentSession(route, sourceURL: url)
        case let .route(.agentOversight(operations)):
            if let oversightPreview {
                await oversightPreview(operations)
            } else {
                await oversightConfirmation.present(operations, showPanel: true)
            }
        case .invalidScopedRoute:
            trace?.mark(.rejected)
            NSApp.activate(ignoringOtherApps: true)
        case let .route(.workspace(route)):
            await routeWorkspace(route, sourceURL: url, trace: trace ?? WorkspaceRevealTrace(), revealed: revealed)
        case let .route(.sessionLookup(route)):
            await routeSessionLookup(route, sourceURL: url, trace: trace ?? WorkspaceRevealTrace())
        case .invalidSessionLookupRoute, .invalidOversightRoute, .invalidWorkspaceRoute, .unsupported:
            trace?.mark(.rejected)
            return
        }
    }

    func route(notificationUserInfo userInfo: [AnyHashable: Any]) async {
        guard let route = AppDeepLinkRoute.parse(notificationUserInfo: userInfo) else {
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        switch route {
        case let .agentSession(agentRoute):
            await self.route(notificationRoute: agentRoute)
        case .workspace, .agentOversight, .sessionLookup:
            return
        case .legacyURL:
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Notification click routing. Unlike in-app `route(agentSession:)`, a click that arrives before any
    /// window is live (cold launch from the notification, or MCP background mode) queues the route URL;
    /// `WindowStatesManager.registerWindowState` drains it once a window registers.
    func route(notificationRoute route: AgentSessionDeepLinkRoute?) async {
        guard let route else {
            NSApp?.activate(ignoringOtherApps: true)
            return
        }
        let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        guard !liveWindows.isEmpty else {
            windowStatesManager.pendingURLs.append(route.url)
            NSApp?.activate(ignoringOtherApps: true)
            if MCPBackgroundModeCoordinator.shared.isBackgrounded {
                MCPBackgroundModeCoordinator.shared.restore()
            }
            return
        }
        _ = await self.route(agentSession: route)
    }

    func route(
        agentSession route: AgentSessionDeepLinkRoute, canReadRunningTranscript: Bool = false
    ) async -> AgentSessionRouteResult {
        await routeAgentSession(route, sourceURL: nil, canReadRunningTranscript: canReadRunningTranscript)
    }

    func routeLoadedAgentSession(sessionID: UUID) async {
        await Self.routeLoadedAgentSession(sessionID: sessionID, resolve: { sessionID in
            self.windowStatesManager.agentSessionLinkCandidates(
                forSessionIDs: [sessionID], includeLocation: false
            )[sessionID] ?? []
        }, isAvailable: { candidate in
            guard let window = self.windowStatesManager.allWindows.first(where: {
                $0.windowID == candidate.windowID && !$0.isClosing
            }), window.workspaceManager.isInitialized,
            let workspace = window.workspaceManager.activeWorkspace,
            workspace.id == candidate.workspaceID else { return false }
            return workspace.composeTabs.contains {
                $0.id == candidate.tabID && $0.activeAgentSessionID == sessionID
            }
        }, prepareNavigation: { route in
            guard let window = self.windowStatesManager.allWindows.first(where: {
                $0.windowID == route.windowID && !$0.isClosing
            }) else { return }
            if window.promptManager.activeComposeTabID != route.tabID {
                await window.promptManager.switchComposeTab(route.tabID)
            }
        }, navigate: { route in
            guard let window = self.windowStatesManager.allWindows.first(where: {
                $0.windowID == route.windowID && !$0.isClosing
            }), window.promptManager.activeComposeTabID == route.tabID else { return }
            let background = MCPBackgroundModeCoordinator.shared
            Self.revealLoadedSession(
                minimized: window.nsWindow?.isMiniaturized == true,
                backgrounded: background.backgroundedWindowID == window.windowID,
                deminiaturize: { window.nsWindow?.deminiaturize(nil) },
                restore: background.restore, focus: window.focusWindowIfPossible
            )
        })
    }

    static func revealLoadedSession(
        minimized: Bool, backgrounded: Bool,
        deminiaturize: () -> Void, restore: () -> Void, focus: () -> Void
    ) {
        if minimized { deminiaturize() }
        if backgrounded { restore() } else { focus() }
    }

    static func routeLoadedAgentSession(
        sessionID: UUID,
        resolve: (UUID) -> [AgentSessionLinkEndpointCandidate],
        isAvailable: (AgentSessionLinkEndpointCandidate) -> Bool,
        prepareNavigation: (AgentSessionDeepLinkRoute) async -> Void = { _ in },
        navigate: (AgentSessionDeepLinkRoute) -> Void
    ) async {
        let matches = resolve(sessionID)
        guard matches.count == 1, let candidate = matches.first, candidate.sessionID == sessionID,
              !candidate.isClosing, !candidate.isDeletionInProgress,
              candidate.eligibilityInput.hasLoadedPersistedState, !candidate.bindingTransitionInProgress,
              isAvailable(candidate) else { return }
        let route = AgentSessionDeepLinkRoute(
            windowID: candidate.windowID, workspaceID: candidate.workspaceID,
            tabID: candidate.tabID, sessionID: sessionID
        )
        await prepareNavigation(route)
        // Switching tabs suspends. Never let an older badge click restore a binding replaced
        // during that suspension; the final check and focus have no intervening actor hop.
        let refreshed = resolve(sessionID)
        guard refreshed.count == 1, let current = refreshed.first,
              current.windowID == candidate.windowID, current.workspaceID == candidate.workspaceID,
              current.tabID == candidate.tabID, current.sessionID == candidate.sessionID,
              current.persistentBindingGeneration == candidate.persistentBindingGeneration,
              current.bindingTransitionGeneration == candidate.bindingTransitionGeneration,
              current.restorationReadiness == candidate.restorationReadiness,
              !current.isClosing, !current.isDeletionInProgress,
              current.eligibilityInput.hasLoadedPersistedState, !current.bindingTransitionInProgress,
              isAvailable(current) else { return }
        navigate(route)
    }

    private func routeLegacyURL(_ url: URL, preferredWindow: WindowState?) async {
        let targetWindow: WindowState? = if let preferredWindow, !preferredWindow.isClosing {
            preferredWindow
        } else {
            legacyTargetWindow(for: url)
        }

        guard let targetWindow else {
            windowStatesManager.pendingURLs.append(url)
            return
        }
        guard let command = targetWindow.decodeOpenCommand(from: url) else {
            targetWindow.handleIncomingURL(url)
            return
        }
        await routeOpenCommand(
            command,
            sourceURL: url,
            receivingWindow: targetWindow,
            attemptedWindowIDs: [targetWindow.windowID]
        )
    }

    private func routeOpenCommand(
        _ command: AppCommand,
        sourceURL: URL,
        receivingWindow: WindowState,
        attemptedWindowIDs: Set<Int>
    ) async {
        guard let folderPath = command.folderPath, !folderPath.isEmpty else {
            receivingWindow.enqueueCommand(command)
            return
        }

        let routingCatalog = await receivingWindow.workspaceManager.workspaceRoutingCatalogSnapshot()
        let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        guard liveWindows.contains(where: { $0 === receivingWindow }) else {
            await rerouteOpenCommand(
                command,
                sourceURL: sourceURL,
                attemptedWindowIDs: attemptedWindowIDs
            )
            return
        }
        guard let routingCatalog else {
            receivingWindow.enqueueCommand(
                command,
                folderRoute: .unresolved(
                    expectedRoot: WorkspaceRootSetKey(paths: [folderPath])
                )
            )
            return
        }
        let expectedRoot = WorkspaceRootSetKey(paths: [folderPath])
        let admitsEphemeral = command.ephemeral == true || command.persist == false
        var candidateRepresentations: [UUID: WorkspaceCandidateRepresentation] = [:]

        // Persistent candidates come from one runtime-owned catalog snapshot. An authority-absent
        // persistent model is visible only while its exact creation task has a retained publication
        // token; live-window supplementation is otherwise restricted to ephemeral workspaces.
        for workspace in routingCatalog {
            candidateRepresentations[workspace.id] = WorkspaceCandidateRepresentation(
                workspace: workspace,
                targetWindow: receivingWindow,
                source: .authority
            )
        }
        for window in liveWindows {
            for workspace in window.workspaceManager.workspaces
                where !workspace.isEphemeral && candidateRepresentations[workspace.id] == nil
            {
                guard let publication = window.workspaceManager.pendingPersistentWorkspacePublication(
                    workspaceID: workspace.id,
                    exactRoot: expectedRoot
                ) else { continue }
                candidateRepresentations[workspace.id] = WorkspaceCandidateRepresentation(
                    workspace: workspace,
                    targetWindow: window,
                    source: .pendingPersistentPublication(publication)
                )
            }
            if admitsEphemeral,
               let activeWorkspace = window.workspaceManager.activeWorkspace,
               activeWorkspace.isEphemeral,
               candidateRepresentations[activeWorkspace.id] == nil
            {
                candidateRepresentations[activeWorkspace.id] = WorkspaceCandidateRepresentation(
                    workspace: activeWorkspace,
                    targetWindow: window,
                    source: .ephemeralLiveWindow
                )
            }
        }

        let candidates = candidateRepresentations.values.map(\.workspace)
        guard let winner = WorkspaceFolderOpenResolver.bestEligibleMatch(
            forFolderPath: folderPath,
            in: candidates,
            admittingEphemeral: admitsEphemeral
        ),
            let winningRepresentation = candidateRepresentations[winner.id]
        else {
            receivingWindow.enqueueCommand(
                command,
                folderRoute: .unresolved(
                    expectedRoot: WorkspaceRootSetKey(paths: [folderPath])
                )
            )
            return
        }

        let targetWindow: WindowState = if case .pendingPersistentPublication = winningRepresentation.source {
            winningRepresentation.targetWindow
        } else if command.focus == true,
                  let activeWindow = liveWindows.first(where: { window in
                      guard let activeWorkspace = window.workspaceManager.activeWorkspace,
                            activeWorkspace.id == winner.id
                      else { return false }
                      return WorkspaceFolderOpenResolver.containsExactRoot(
                          folderPath,
                          in: activeWorkspace
                      )
                  })
        {
            activeWindow
        } else {
            winningRepresentation.targetWindow
        }

        guard !targetWindow.isClosing else {
            await rerouteOpenCommand(
                command,
                sourceURL: sourceURL,
                attemptedWindowIDs: attemptedWindowIDs.union([targetWindow.windowID])
            )
            return
        }
        let folderRoute: FolderRouteState = switch winningRepresentation.source {
        case .authority:
            .authorityExactRoot(expectedRoot: expectedRoot)
        case let .pendingPersistentPublication(publication):
            .pendingPersistentPublication(publication)
        case .ephemeralLiveWindow:
            .ephemeralLiveWindowSupplement(
                workspaceID: winner.id,
                expectedRoot: expectedRoot
            )
        }
        targetWindow.enqueueCommand(command, folderRoute: folderRoute)
    }

    private func rerouteOpenCommand(
        _ command: AppCommand,
        sourceURL: URL,
        attemptedWindowIDs: Set<Int>
    ) async {
        guard let retryWindow = legacyTargetWindow(
            for: sourceURL,
            excluding: attemptedWindowIDs
        ) else {
            windowStatesManager.pendingURLs.append(sourceURL)
            return
        }
        await routeOpenCommand(
            command,
            sourceURL: sourceURL,
            receivingWindow: retryWindow,
            attemptedWindowIDs: attemptedWindowIDs.union([retryWindow.windowID])
        )
    }

    private func legacyTargetWindow(
        for url: URL,
        excluding attemptedWindowIDs: Set<Int> = []
    ) -> WindowState? {
        let liveWindows = windowStatesManager.allWindows.filter {
            !$0.isClosing && !attemptedWindowIDs.contains($0.windowID)
        }
        switch Self.legacyWindowPreference(for: url) {
        case .earliest:
            return liveWindows.first
        case .latest:
            return liveWindows.last
        }
    }

    private func routeSessionLookup(_ route: AgentSessionLookupDeepLinkRoute, sourceURL: URL, trace: WorkspaceRevealTrace) async {
        trace.mark(.entry)
        var outcome = WorkspaceRevealTrace.Point.stopped
        defer { trace.mark(outcome) }
        let id = route.workspaceID
        let sessionID = route.sessionID
        func available() -> Bool {
            !Task.isCancelled && !windowStatesManager.isTerminating
        }
        guard available() else { return }
        let windows = windowStatesManager.allWindows.filter { !$0.isClosing }
        guard !windows.isEmpty else {
            windowStatesManager.pendingURLs.append(sourceURL)
            outcome = .queued
            return
        }
        trace.mark(.navigationStart)
        guard await windowStatesManager.workspaceNavigation.begin(id) else { return }
        defer { windowStatesManager.workspaceNavigation.end(id) }
        trace.mark(.route)
        await windowStatesManager.awaitInitialCatalogForWorkspaceRoutingIfNeeded(workspaceID: id)
        trace.mark(.catalogReady)
        guard available() else { return }
        trace.mark(.restoreStart)
        await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id)
        trace.mark(.restoreEnd)
        guard available() else { return }

        func eligible(_ window: WindowState) -> Bool {
            available() && !window.isClosing && !window.hasUnfinishedRestoreExecution
                && window.workspaceManager.isInitialized && !window.workspaceManager.isSwitchingWorkspace
                && window.workspaceManager.activeWorkspaceSwitch == nil
                && windowStatesManager.allWindows.contains { $0 === window }
        }
        func showing(_ window: WindowState) -> Bool {
            eligible(window) && window.workspaceManager.activeWorkspaceID == id
                && window.workspaceManager.activeWorkspace?.composeTabsDecodeWasLossy == false
        }
        func carriers(includeWriters: Bool = true) -> AgentSessionCarrierResolver.Snapshot {
            AgentSessionCarrierResolver.capture(
                windows: windowStatesManager.allWindows.filter { !$0.isClosing },
                sessionIDs: [sessionID], includeRuntimeOwners: includeWriters
            )
        }
        func live(_ sessionID: UUID) -> [AgentSessionLinkEndpointCandidate] {
            let census = carriers()
            guard census.agrees(sessionID: sessionID, workspaceID: id) else { return [] }
            // Two presentations can agree about one runtime. Only the current
            // writer can receive a focus request, never a stale window hint.
            if let owner = census.presenter(sessionID: sessionID, workspaceID: id) {
                let viewModel = owner.location.window.agentModeViewModel
                let candidates = viewModel.agentSessionLinkCandidates(forSessionIDs: [sessionID], includeLocation: false)
                return (candidates[sessionID] ?? []).filter { $0.tabID == owner.location.tab.id }
            }
            return windowStatesManager.allWindows.filter { !$0.isClosing && $0.workspaceManager.activeWorkspaceID == id }.flatMap {
                $0.agentModeViewModel.agentSessionLinkCandidates(forSessionIDs: [sessionID], includeLocation: false)[sessionID] ?? []
            }
        }
        func hasOpenCarrier(tabID: UUID, presenter: WindowState? = nil) -> Bool {
            // During hydration the destination itself can have a pending writer.
            // Keep checking the global placement while the runtime fences its commit.
            let census = carriers(includeWriters: presenter != nil)
            guard census.agrees(sessionID: sessionID, workspaceID: id) else { return false }
            let owner = census.presenter(sessionID: sessionID, workspaceID: id, tabID: tabID)
            let allowsReplicas = presenter != nil && owner?.location.window === presenter
            var count = 0
            func matches(_ tab: ComposeTabState) -> Bool {
                tab.id == tabID || tab.activeAgentSessionID == sessionID
            }
            for scene in windowStatesManager.allWindows where !scene.isClosing && scene.workspaceManager.activeWorkspaceID == id {
                guard let workspace = scene.workspaceManager.activeWorkspace, !workspace.composeTabsDecodeWasLossy else { return false }
                let opened = workspace.composeTabs.filter(matches)
                let stashed = workspace.stashedTabs.filter { matches($0.tab) }
                guard opened.count + stashed.count <= 1 else { return false }
                if let stash = stashed.first {
                    guard !allowsReplicas, workspace.stashedTabs.count(where: { $0.id == stash.id }) == 1 else { return false }
                }
                if allowsReplicas, let tab = opened.first, tab.id != tabID || tab.activeAgentSessionID != sessionID { return false }
                count += opened.count + stashed.count
            }
            return count == 1 || (allowsReplicas && count > 1)
        }
        func focus(_ window: WindowState, tabID: UUID) {
            guard showing(window), window.promptManager.activeComposeTabID == tabID,
                  window.agentModeViewModel.sessions[tabID]?.activeAgentSessionID == sessionID else { return }
            if MCPBackgroundModeCoordinator.shared.backgroundedWindowID == window.windowID {
                trace.mark(.backgroundRestore)
                MCPBackgroundModeCoordinator.shared.restore()
            } else {
                let minimized = window.nsWindow?.isMiniaturized == true
                trace.markRequest(for: window, immediate: false, minimized: minimized)
                if minimized { window.nsWindow?.deminiaturize(nil) }
                trace.mark(.focusStart)
                window.focusWindowIfPossible()
                trace.mark(.returned)
            }
            trace.beforeWaiting(.revealBeforeWaiting)
            outcome = .revealReturned
            if route.interactionID != nil, showing(window), window.promptManager.activeComposeTabID == tabID,
               window.agentModeViewModel.sessions[tabID]?.activeAgentSessionID == sessionID
            {
                window.agentModeViewModel.notificationAttention.revealRequests.send(tabID)
            }
        }
        func navigateExact(_ window: WindowState, tabID: UUID) async {
            guard let original = window.workspaceManager.activeWorkspace,
                  await window.navigateAgentDeepLinkTab(
                      tabID, sessionID: sessionID, workspaceID: id, workspaceLink: true, trace: trace,
                      lookupIsCurrent: {
                          guard showing(window), let current = window.workspaceManager.activeWorkspace,
                                AgentSavedSessionTargetLoader.sameStorage(original, current) else { return false }
                          return hasOpenCarrier(tabID: tabID)
                              && window.agentModeViewModel.preparedSessionRuntimes?.hasPreparedRuntime(sessionID) != true
                      }
                  ) == .routed else { return }
            let final = live(sessionID)
            guard final.count == 1, final.first?.windowID == window.windowID, final.first?.tabID == tabID,
                  final.first?.eligibilityInput.hasLoadedPersistedState == true, final.first?.bindingTransitionInProgress == false,
                  final.first?.isDeletionInProgress == false else { return }
            focus(window, tabID: tabID)
        }
        func navigateLive() async -> Bool {
            guard available(), carriers().agrees(sessionID: sessionID, workspaceID: id) else { return true }
            trace.mark(.matchStart)
            let matches = live(sessionID)
            trace.mark(.matchEnd)
            guard !matches.isEmpty else { return false }
            guard matches.count == 1, let match = matches.first,
                  let window = windowStatesManager.allWindows.first(where: { $0.windowID == match.windowID }) else { return true }
            guard showing(window), !match.isDeletionInProgress, !match.bindingTransitionInProgress,
                  hasOpenCarrier(tabID: match.tabID, presenter: match.eligibilityInput.hasLoadedPersistedState ? window : nil) else { return true }
            if !match.eligibilityInput.hasLoadedPersistedState {
                // A restored but unhydrated tab is already the exact carrier; do not redirect it.
                await navigateExact(window, tabID: match.tabID)
                return true
            }
            await Self.routeLoadedAgentSession(sessionID: sessionID, resolve: live, isAvailable: {
                $0.windowID == window.windowID && $0.workspaceID == id && showing(window) && hasOpenCarrier(tabID: match.tabID, presenter: window)
            }, prepareNavigation: { target in
                if window.promptManager.activeComposeTabID != target.tabID {
                    await window.promptManager.switchComposeTab(target.tabID, trace: trace)
                }
            }, navigate: { target in
                focus(window, tabID: target.tabID)
            })
            return true
        }
        func canonicalWorkspace() async -> WorkspaceModel? {
            trace.mark(.resolveStart)
            defer { trace.mark(.resolveEnd) }
            let store = workspaceStore ?? AppDomainRuntimeComposition.shared.runtime.workspaceStore
            guard let snapshot = await store.canonicalWorkspaceSnapshot(id), snapshot.health.acceptsMutations,
                  let workspace = try? WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                      documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL,
                      preserveUnreadableDocument: false
                  ), workspace.id == id, !workspace.isEphemeral, !workspace.composeTabsDecodeWasLossy,
                  workspace.consolidatedIntoWorkspaceID == nil else { return nil }
            return workspace
        }
        let canonical = route.opensWorkspace ? await canonicalWorkspace() : nil
        guard available(), !route.opensWorkspace || canonical != nil else { return }
        if await navigateLive() { return }
        let savedWorkspace = if let canonical { canonical } else { await canonicalWorkspace() }
        guard let workspace = savedWorkspace, available() else { return }
        trace.mark(.savedLookup)
        let saved = await AgentSavedSessionTargetLoader.load(
            sessionID: sessionID, workspaces: [workspace],
            readRecord: { try await AgentSessionDataService.shared.metadataRecordForSessionID($0, for: $1) },
            currentMetadata: { _ in nil }, currentWorkspace: { _ in workspace },
            isAvailable: available, isCurrent: { Self.matchesSavedCarrier($0, in: workspace) }
        )
        trace.mark(.savedLookupEnd)
        guard available() else { return }
        if await navigateLive() { return }
        guard case let .success(target) = saved,
              let current = await canonicalWorkspace(), current == workspace,
              Self.matchesSavedCarrier(target, in: current), available() else { return }
        if await navigateLive() { return }

        func matchingWindow() -> WindowState? {
            let matches = windowStatesManager.allWindows.filter { window in
                guard showing(window), let active = window.workspaceManager.activeWorkspace else { return false }
                return Self.matchesSavedCarrier(target, in: active)
            }
            return matches.first { $0.windowID == route.windowID } ?? matches.first
        }
        let window: WindowState
        if let existing = matchingWindow() {
            window = existing
        } else {
            guard !windowStatesManager.allWindows.contains(where: showing) else { return }
            // A catalog match is not permission to replace the workspace in an existing scene.
            trace.mark(.openStart)
            guard let opened = try? await windowStatesManager.openNewMainWindow(matchingRestoreWorkspaceID: id) else { return }
            var claimed = false
            defer { if !claimed { opened.discardUnusedNavigationWindow() } }
            trace.mark(.opened)
            await opened.awaitWorkspaceRoutingReadiness()
            trace.mark(.ready)
            trace.mark(.restoreStart)
            await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id, openedWindowID: opened.windowID)
            trace.mark(.restoreEnd)
            guard eligible(opened) else { return }
            if let existing = matchingWindow() {
                claimed = existing === opened
                window = existing
            } else {
                guard opened.workspaceManager.activeWorkspace == nil,
                      let latest = await canonicalWorkspace(), latest == current, eligible(opened),
                      Self.matchesSavedCarrier(target, in: latest),
                      carriers().agrees(sessionID: sessionID, workspaceID: id),
                      opened.workspaceManager.activeWorkspace == nil,
                      !windowStatesManager.allWindows.contains(where: showing) else { return }
                trace.mark(.switchStart)
                let switched = await opened.workspaceManager.requestWorkspaceSwitch(
                    to: latest, saveState: true, reason: "sessionLookupDeepLink", silent: true
                ).didSwitch
                trace.mark(.switchEnd)
                guard switched else { return }
                claimed = true
                window = opened
            }
        }
        if await navigateLive() { return }
        guard showing(window), let active = window.workspaceManager.activeWorkspace,
              Self.matchesSavedCarrier(target, in: active) else { return }
        await navigateExact(window, tabID: target.tab.id)
    }

    private static func matchesSavedCarrier(_ target: AgentSavedSessionTargetLoader.Target, in workspace: WorkspaceModel) -> Bool {
        guard !workspace.composeTabsDecodeWasLossy, AgentSavedSessionTargetLoader.sameStorage(target.workspace, workspace),
              let tab = target.carrier(in: workspace) else { return false }
        if let stash = target.stashedTabID, workspace.stashedTabs.count(where: { $0.id == stash }) != 1 { return false }
        return tab.activeAgentSessionID == target.tab.activeAgentSessionID
    }

    /// Presentation only. An already hydrated transcript must match the live writer, selected
    /// carrier and URL in one main-actor turn. Never select, hydrate or open on this path.
    static func displayedWorkspace(_ route: WorkspaceDeepLinkRoute, windows: [WindowState]) -> WindowState? {
        let id = route.workspaceID
        var target: WindowState?
        for window in windows where window.workspaceManager.activeWorkspaceID == id {
            guard target == nil else { return nil }
            target = window
        }
        guard let target, !target.isClosing, !target.hasUnfinishedRestoreExecution else { return nil }
        let manager = target.workspaceManager
        guard manager.isInitialized, !manager.isSwitchingWorkspace, manager.activeWorkspaceSwitch == nil,
              manager.isWorkspaceAvailableForWindowRestoration(id), manager.domainWorkspaceHealthByID[id]?.acceptsMutations != false,
              manager.activeWorkspace?.composeTabsDecodeWasLossy == false else { return nil }
        guard let tab = route.tabID else { return target }
        let vm = target.agentModeViewModel
        guard let session = route.sessionID, target.promptManager.activeComposeTabID == tab, manager.activeWorkspace?.activeComposeTabID == tab,
              vm.isAgentSessionDisplayed(tabID: tab, sessionID: session), vm.isActiveTranscriptPresentationHydrated(for: tab),
              vm.activeSessionLoadInProgressTabID != tab, !vm.isAwaitingWorkspaceAdoption,
              vm.preparedSessionRuntimes?.hasPreparedRuntime(session) != true,
              let carrier = manager.uniqueSessionCarrier(tabID: tab), carrier.workspaceID == id,
              carrier.stashedTabID == nil, carrier.tab.activeAgentSessionID == session,
              manager.sessionCarriers(sessionIDs: [session]).count == 1,
              vm.ownerValidatedSessionIndex[session]?.tabID == tab,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(workspaceID: id, sessionID: session),
              writer.session === vm.sessions[tab], let query = writer.query(), query.commandRejection == nil,
              writer.session.hasLoadedPersistedState, vm.ui.composer.props.currentTabID == tab,
              let submit = vm.ui.composer.props.submitTarget, submit.tabID == tab, submit.expectedWriterIdentity == writer.identity,
              submit.expectedSourceTabSessionIdentity == ObjectIdentifier(writer.session),
              vm.activeTranscriptPresentation.hydratedPersistentBinding == writer.session.persistentSessionBindingIdentity,
              vm.activeTranscriptPresentation.hydratedBindingTransitionGeneration == writer.session.bindingTransitionGeneration
        else { return nil }
        return target
    }

    func receiveOpenURLs(_ urls: [URL], trace: WorkspaceRevealTrace) -> WindowState? {
        guard urls.count == 1, !windowStatesManager.isTerminating, !windowStatesManager.isLoadingWindowRestoreSnapshot,
              !MCPBackgroundModeCoordinator.shared.isBackgrounded else { return nil }
        return Self.revealDisplayedWorkspace(
            urls[0],
            windows: windowStatesManager.allWindows,
            navigation: windowStatesManager.workspaceNavigation,
            attached: { $0.nsWindow != nil }
        ) { target in
            if let id = target.workspaceManager.activeWorkspaceID { target.lastFastWorkspaceReveal = (id, trace.receipt) }
            Self.reveal(target, trace: trace, immediate: true)
        }
    }

    static func revealDisplayedWorkspace(
        _ url: URL, windows: [WindowState], navigation: WorkspaceWindowNavigation,
        attached: (WindowState) -> Bool, reveal: (WindowState) -> Void
    ) -> WindowState? {
        guard case let .route(.workspace(route)) = AppDeepLinkRoute.parse(url: url),
              let target = displayedWorkspace(route, windows: windows),
              !target.promptManager.isSwitchingComposeTab, attached(target), navigation.beginIfIdle(route.workspaceID) else { return nil }
        reveal(target)
        return target
    }

    private static func reveal(_ target: WindowState, trace: WorkspaceRevealTrace, immediate: Bool) {
        let native = target.nsWindow
        let minimized = native?.isMiniaturized == true
        trace.markRequest(for: target, immediate: immediate, minimized: minimized)
        if minimized { native?.deminiaturize(nil) }
        trace.mark(.focusStart)
        target.focusWindowIfPossible()
        trace.mark(.returned)
        trace.beforeWaiting(.revealBeforeWaiting)
        DispatchQueue.main.async { [weak native] in
            trace.mark(.nextQueue, fields: ["visible": native?.isVisible == true ? 1 : 0, "key": native?.isKeyWindow == true ? 1 : 0])
        }
    }

    private func routeWorkspace(_ route: WorkspaceDeepLinkRoute, sourceURL: URL, trace: WorkspaceRevealTrace, revealed: WindowState?) async {
        trace.mark(.entry, fields: ["immediate": revealed == nil ? 0 : 1])
        var outcome = WorkspaceRevealTrace.Point.stopped
        defer { trace.mark(outcome) }
        let id = route.workspaceID
        if revealed == nil {
            guard !windowStatesManager.isTerminating, !Task.isCancelled else { return }
            guard windowStatesManager.allWindows.contains(where: { !$0.isClosing }) else {
                windowStatesManager.pendingURLs.append(sourceURL)
                outcome = .queued
                return
            }
            trace.mark(.navigationStart)
            guard await windowStatesManager.workspaceNavigation.begin(id) else { return }
        }
        // A synchronous reveal reserved the same navigation slot before calling AppKit.
        defer { windowStatesManager.workspaceNavigation.end(id) }
        trace.mark(.route)
        await windowStatesManager.awaitInitialCatalogForWorkspaceRoutingIfNeeded(workspaceID: id)
        trace.mark(.catalogReady)
        guard !windowStatesManager.isTerminating, !Task.isCancelled else { return }

        func isShowing(_ window: WindowState) -> Bool {
            !window.isClosing && window.workspaceManager.isInitialized && !window.workspaceManager.isSwitchingWorkspace
                && window.workspaceManager.activeWorkspaceSwitch == nil && window.workspaceManager.activeWorkspaceID == id
        }
        func matchingWindow() -> WindowState? {
            trace.mark(.matchStart)
            defer { trace.mark(.matchEnd) }
            guard !windowStatesManager.isLoadingWindowRestoreSnapshot else { return nil }
            if let sessionID = route.sessionID, let tabID = route.tabID {
                let census = AgentSessionCarrierResolver.capture(
                    windows: windowStatesManager.allWindows, sessionIDs: [sessionID], includeRuntimeOwners: true
                )
                if let owner = census.presenter(sessionID: sessionID, workspaceID: id, tabID: tabID),
                   isShowing(owner.location.window), !owner.location.window.hasUnfinishedRestoreExecution
                {
                    return owner.location.window
                }
            }
            let ordered = NSApp?.orderedWindows ?? []
            var positions: [ObjectIdentifier: Int] = [:]
            for (index, window) in ordered.enumerated() {
                let key = ObjectIdentifier(window.sheetParent ?? window)
                if positions[key] == nil { positions[key] = index }
            }
            return Self.preferredWorkspaceWindow(windowStatesManager.allWindows) { window in
                guard isShowing(window), !window.hasUnfinishedRestoreExecution, let native = window.nsWindow else { return nil }
                let displaysHint = route.tabID.map { tab in
                    window.promptManager.activeComposeTabID == tab && (
                        route.sessionID == nil
                            || window.agentModeViewModel.isAgentSessionDisplayed(tabID: tab, sessionID: route.sessionID)
                    )
                } ?? false
                return (displaysHint ? 0 : 1, positions[ObjectIdentifier(native)] ?? Int.max, window.windowID)
            }
        }

        func resolve() async -> WorkspaceModel? {
            trace.mark(.resolveStart)
            defer { trace.mark(.resolveEnd) }
            let store = workspaceStore ?? AppDomainRuntimeComposition.shared.runtime.workspaceStore
            guard let snapshot = await store.canonicalWorkspaceSnapshot(id), snapshot.health.acceptsMutations,
                  let workspace = try? WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                      documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL
                  ), workspace.id == id, !workspace.isEphemeral, workspace.consolidatedIntoWorkspaceID == nil,
                  !self.windowStatesManager.isTerminating, !Task.isCancelled else { return nil }
            return workspace
        }
        if let revealed {
            // Never switch back or refocus after the user moved on during the canonical read.
            guard await resolve() != nil else { return }
            outcome = .immediateDone
            guard let tab = route.tabID else { return }
            guard Self.displayedWorkspace(route, windows: windowStatesManager.allWindows) === revealed,
                  !revealed.promptManager.isSwitchingComposeTab, matchingWindow() === revealed
            else {
                outcome = .stale
                return
            }
            let result = await revealed.navigateAgentDeepLinkTab(tab, sessionID: route.sessionID, workspaceID: id, workspaceLink: true, trace: trace)
            trace.mark(result == .routed ? .hintApplied : .hintFailed)
            return
        }
        await Self.routeWorkspaceTarget(resolve: resolve, matchingWindow: matchingWindow, waitForRestore: {
            trace.mark(.restoreStart)
            defer { trace.mark(.restoreEnd) }
            return await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id)
        }, open: { (workspace: WorkspaceModel) -> WindowState? in
            trace.mark(.openStart)
            guard !windowStatesManager.isTerminating, let opened = try? await windowStatesManager.openNewMainWindow(
                matchingRestoreWorkspaceID: id
            ) else { return nil }
            var claimed = false
            defer { if !claimed { opened.discardUnusedNavigationWindow() } }
            trace.mark(.opened)
            await opened.awaitWorkspaceRoutingReadiness()
            trace.mark(.ready)
            trace.mark(.restoreStart)
            await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id, openedWindowID: opened.windowID)
            trace.mark(.restoreEnd)
            guard !windowStatesManager.isTerminating, !Task.isCancelled, !opened.isClosing,
                  windowStatesManager.allWindows.contains(where: { $0 === opened }) else { return nil }
            if let existing = matchingWindow() {
                claimed = existing === opened
                return existing
            }
            if !isShowing(opened) {
                if opened.workspaceManager.activeWorkspace != nil {
                    return nil
                }
                trace.mark(.switchStart)
                let switched = await opened.workspaceManager.requestWorkspaceSwitch(
                    to: workspace, saveState: true, reason: "workspaceDeepLink", silent: true
                ).didSwitch
                trace.mark(.switchEnd)
                guard switched else { return nil }
            }
            claimed = true
            return opened
        }, show: { target in
            guard isShowing(target), !windowStatesManager.isTerminating, !Task.isCancelled else { return }
            outcome = await presentWorkspace(route, in: target, trace: trace, isShowing: isShowing) {
                Self.reveal(target, trace: trace, immediate: false)
            }
        })
    }

    @discardableResult
    func presentWorkspace(
        _ route: WorkspaceDeepLinkRoute, in target: WindowState, trace: WorkspaceRevealTrace,
        isShowing: (WindowState) -> Bool, reveal: @MainActor () -> Void
    ) async -> WorkspaceRevealTrace.Point {
        // The per-workspace navigation slot is held through the entire switch.
        let id = route.workspaceID
        if let newer = target.lastFastWorkspaceReveal, newer.workspaceID == id, newer.receipt > trace.receipt { return .stale }
        if let tabID = route.tabID {
            // Fast tab state alone does not guarantee the native editor has exchanged drafts.
            let result = await target.navigateAgentDeepLinkTab(tabID, sessionID: route.sessionID, workspaceID: id, workspaceLink: true, trace: trace)
            trace.mark(result == .routed ? .hintApplied : .hintFailed)
        }
        // Tab and session are hints. A failed hint still fronts the valid workspace.
        guard isShowing(target), windowStatesManager.allWindows.contains(where: { $0 === target }),
              !windowStatesManager.isTerminating, !Task.isCancelled else { return .stopped }
        if MCPBackgroundModeCoordinator.shared.backgroundedWindowID == target.windowID {
            trace.mark(.backgroundRestore)
            MCPBackgroundModeCoordinator.shared.restore()
            trace.beforeWaiting(.revealBeforeWaiting)
            return .revealReturned
        }
        reveal()
        return .revealReturned
    }

    static func preferredWorkspaceWindow<Window>(
        _ windows: [Window], rank: (Window) -> (Int, Int, Int)?
    ) -> Window? {
        var best: (Window, (Int, Int, Int))?
        for window in windows {
            guard let score = rank(window), best.map({ score < $0.1 }) ?? true else { continue }
            best = (window, score)
        }
        return best?.0
    }

    static func routeWorkspaceTarget<Workspace, Window>(
        resolve: () async -> Workspace?, matchingWindow: () -> Window?,
        waitForRestore: () async -> Bool = { false },
        open: (Workspace) async -> Window?, show: (Window) async -> Void
    ) async {
        guard let workspace = await resolve(), !Task.isCancelled else { return }
        var existing = matchingWindow()
        if existing == nil, await waitForRestore() {
            existing = matchingWindow()
        }
        guard !Task.isCancelled else { return }
        if let existing {
            await show(existing)
        } else if let opened = await open(workspace), !Task.isCancelled {
            await show(opened)
        }
    }

    @discardableResult
    private func routeAgentSession(
        _ route: AgentSessionDeepLinkRoute, sourceURL: URL?, canReadRunningTranscript: Bool = false
    ) async -> AgentSessionRouteResult {
        guard await windowStatesManager.workspaceNavigation.begin(route.workspaceID) else { return .workspaceUnavailable }
        defer { windowStatesManager.workspaceNavigation.end(route.workspaceID) }
        let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        guard !liveWindows.isEmpty else {
            if let sourceURL {
                windowStatesManager.pendingURLs.append(sourceURL)
                NSApp?.activate(ignoringOtherApps: true)
            }
            return .workspaceUnavailable
        }
        // Cold-launch URLs may drain as soon as a window registers.
        for window in liveWindows where !window.isClosing && !window.workspaceManager.isInitialized {
            guard !Task.isCancelled, !windowStatesManager.isTerminating else { return .workspaceUnavailable }
            await window.workspaceManager.awaitInitialized()
        }
        await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: route.workspaceID)
        await windowStatesManager.awaitInitialCatalogForWorkspaceRoutingIfNeeded(workspaceID: route.workspaceID)
        guard !windowStatesManager.isTerminating, !Task.isCancelled else { return .workspaceUnavailable }
        return await Self.routeAgentSessionTarget(route, candidates: { () -> [AgentSessionCandidate<WindowState>] in
            guard !self.windowStatesManager.isTerminating else { return [] }
            let windows = self.windowStatesManager.allWindows.filter { !$0.isClosing }
            // A notification's window is a hint. Resolve the exact live binding
            // before focusing or switching anything, including after a catalog await.
            if let sessionID = route.sessionID {
                let evidence = AgentSessionCarrierResolver.capture(
                    windows: windows, sessionIDs: [sessionID], includeRuntimeOwners: true
                )
                guard evidence.agrees(sessionID: sessionID, workspaceID: route.workspaceID) else { return [] }
                if let owner = evidence.presenter(
                    sessionID: sessionID, workspaceID: route.workspaceID, tabID: route.tabID
                ) {
                    let window = owner.location.window
                    let manager = window.workspaceManager
                    guard manager.isInitialized, !manager.isSwitchingWorkspace, manager.activeWorkspaceSwitch == nil,
                          !window.hasUnfinishedRestoreExecution, let workspace = manager.activeWorkspace
                    else { return [.unready] }
                    return [.showing(window, workspace)]
                }
            }
            let preferred = windows.first { $0.windowID == route.windowID }
            let ordered = preferred.map { [$0] } ?? []
            return (ordered + windows.filter { $0 !== preferred }).compactMap { window in
                let manager = window.workspaceManager
                let showingTarget = manager.activeWorkspaceID == route.workspaceID
                guard manager.isInitialized, !manager.isSwitchingWorkspace, manager.activeWorkspaceSwitch == nil,
                      !window.hasUnfinishedRestoreExecution
                else { return showingTarget ? .unready : nil }
                if showingTarget {
                    guard let workspace = manager.activeWorkspace, workspace.id == route.workspaceID else { return .unready }
                    return .showing(window, workspace)
                }
                guard let workspace = manager.workspace(withID: route.workspaceID) else { return nil }
                return .canSwitch(window, localEphemeralWorkspace: workspace.isEphemeral ? workspace : nil)
            }
        }, resolveWorkspace: {
            let store = AppDomainRuntimeComposition.shared.runtime.workspaceStore
            guard let snapshot = await store.canonicalWorkspaceSnapshot(route.workspaceID), snapshot.health.acceptsMutations else { return nil }
            return try? WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: snapshot.document.documentBytes,
                fileURL: snapshot.document.fileURL,
                preserveUnreadableDocument: false
            )
        }, navigate: { window, workspace in
            await window.routeToAgentSession(route, validatedWorkspace: workspace, canReadRunningTranscript: canReadRunningTranscript)
        })
    }

    enum AgentSessionCandidate<Window> {
        case showing(Window, WorkspaceModel)
        case canSwitch(Window, localEphemeralWorkspace: WorkspaceModel? = nil)
        case unready
    }

    static func containsAgentDeepLinkTab(_ tabID: UUID, in workspace: WorkspaceModel) -> Bool {
        workspace.composeTabs.contains { $0.id == tabID } || workspace.stashedTabs.contains { $0.tab.id == tabID }
    }

    static func routeAgentSessionTarget<Window>(
        _ route: AgentSessionDeepLinkRoute,
        candidates: () -> [AgentSessionCandidate<Window>],
        resolveWorkspace: () async -> WorkspaceModel?,
        navigate: (Window, WorkspaceModel) async -> AgentSessionRouteResult
    ) async -> AgentSessionRouteResult {
        var snapshot = candidates()
        var readWorkspace = false
        var workspace: WorkspaceModel?
        while !Task.isCancelled {
            var hasActiveCopy = false
            var hasUnreadyCopy = false
            var switchTarget: (window: Window, localEphemeralWorkspace: WorkspaceModel?)?
            for candidate in snapshot {
                switch candidate {
                case let .showing(window, activeWorkspace):
                    hasActiveCopy = true
                    if activeWorkspace.composeTabsDecodeWasLossy {
                        hasUnreadyCopy = true
                    } else if containsAgentDeepLinkTab(route.tabID, in: activeWorkspace) {
                        return await navigate(window, activeWorkspace)
                    }
                case let .canSwitch(window, localEphemeralWorkspace):
                    if switchTarget == nil { switchTarget = (window, localEphemeralWorkspace) }
                case .unready:
                    hasUnreadyCopy = true
                }
            }
            if hasUnreadyCopy { return .workspaceUnavailable }
            if hasActiveCopy { return .tabUnavailable }
            guard let switchTarget else { return .workspaceUnavailable }
            let destination = switchTarget.localEphemeralWorkspace ?? workspace
            if switchTarget.localEphemeralWorkspace != nil || readWorkspace {
                guard let destination, destination.id == route.workspaceID,
                      !destination.composeTabsDecodeWasLossy else { return .workspaceUnavailable }
                guard containsAgentDeepLinkTab(route.tabID, in: destination) else { return .tabUnavailable }
                return await navigate(switchTarget.window, destination)
            }
            workspace = await resolveWorkspace()
            readWorkspace = true
            snapshot = candidates()
        }
        return .workspaceUnavailable
    }

    nonisolated static func legacyWindowPreference(for url: URL) -> LegacyWindowPreference {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           components.host?.lowercased() == "prompt"
        {
            return .earliest
        }
        return .latest
    }

    enum LegacyWindowPreference: Equatable {
        case earliest
        case latest
    }
}
