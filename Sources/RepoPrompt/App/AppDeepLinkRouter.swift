import AppKit
import Combine
import Foundation
import os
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

    enum SpotlightRouteOutcome: Equatable {
        case revealed
        case stale
        case ambiguous
        case blockedByDeletion
        case cancelled
        case unavailable

        var logLabel: String {
            switch self {
            case .revealed: "revealed"
            case .stale: "stale"
            case .ambiguous: "ambiguous"
            case .blockedByDeletion: "deleting"
            case .cancelled: "cancelled"
            case .unavailable: "unavailable"
            }
        }
    }

    struct SpotlightRevealContext: Equatable {
        let windowID: Int
        let sceneID: UUID
        let workspaceID: UUID
        let tabID: UUID?
        let minimized: Bool
        let backgrounded: Bool
    }

    static let shared = AppDeepLinkRouter()

    var onSpotlightStaleHit: ((SpotlightWindowItemID) -> Void)?

    private let windowStatesManager: WindowStatesManager
    private let workspaceStore: DomainWorkspaceStore?
    private let oversightPreview: (@MainActor ([AgentOversightDeepLinkOperation]) async -> Void)?
    private let spotlightDeletionRegistry: AgentSessionDeletionRegistry
    private let spotlightNotificationCenter: NotificationCenter
    private let spotlightRevealOverride: (@MainActor (WindowState, SpotlightRevealContext) -> Void)?
    private let spotlightUserFocusCheck: @MainActor (NSWindow) -> Bool
    private let spotlightLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "RepoPrompt",
        category: "SpotlightWindows"
    )
    private var spotlightRequestGeneration: UInt64 = 0
    private var spotlightRequestCancel: (() -> Void)?
    private var spotlightCancellationObservers: Set<AnyCancellable> = []
    private var observedSpotlightWorkspaceSwitchWindowIDs: Set<Int> = []
    #if DEBUG
        var test_spotlightBeforeHydrationHook: (@MainActor (SpotlightWindowItemID) async -> Void)?
        var test_spotlightBeforeTabSwitchHook: (@MainActor (SpotlightWindowItemID) async -> Void)?
    #endif
    private lazy var oversightConfirmation = AppOversightConfirmation(manager: windowStatesManager)

    private init() {
        windowStatesManager = WindowStatesManager.shared
        workspaceStore = nil
        oversightPreview = nil
        spotlightDeletionRegistry = .shared
        spotlightNotificationCenter = .default
        spotlightRevealOverride = nil
        spotlightUserFocusCheck = { WindowOperatorPresence.isUserFocus(NSApp?.currentEvent, windowNumber: $0.windowNumber) }
    }

    init(
        windowStatesManager: WindowStatesManager,
        workspaceStore: DomainWorkspaceStore? = nil,
        oversightPreview: (@MainActor ([AgentOversightDeepLinkOperation]) async -> Void)? = nil,
        spotlightDeletionRegistry: AgentSessionDeletionRegistry? = nil,
        spotlightNotificationCenter: NotificationCenter = .default,
        spotlightRevealOverride: (@MainActor (WindowState, SpotlightRevealContext) -> Void)? = nil,
        spotlightUserFocusCheck: (@MainActor (NSWindow) -> Bool)? = nil
    ) {
        self.windowStatesManager = windowStatesManager
        self.workspaceStore = workspaceStore
        self.oversightPreview = oversightPreview
        self.spotlightDeletionRegistry = spotlightDeletionRegistry ?? .shared
        self.spotlightNotificationCenter = spotlightNotificationCenter
        self.spotlightRevealOverride = spotlightRevealOverride
        self.spotlightUserFocusCheck = spotlightUserFocusCheck ?? {
            WindowOperatorPresence.isUserFocus(NSApp?.currentEvent, windowNumber: $0.windowNumber)
        }
    }

    func route(url: URL) async {
        await route(url: url, preferredLegacyWindow: nil)
    }

    func route(url: URL, preferredLegacyWindow: WindowState?, trace: WorkspaceRevealTrace? = nil, revealed: WindowState? = nil) async {
        cancelSpotlightNavigation()
        switch AppDeepLinkRoute.parse(url: url) {
        case .route(.agentsMapSettings):
            SettingsWindowCoordinator.showAgentsMap(for: url, in: windowStatesManager)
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
        cancelSpotlightNavigation()
        guard let route = AppDeepLinkRoute.parse(notificationUserInfo: userInfo) else {
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        switch route {
        case let .agentSession(agentRoute):
            await self.route(notificationRoute: agentRoute)
        case .workspace, .agentOversight, .sessionLookup, .agentsMapSettings:
            return
        case .legacyURL:
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Notification click routing. Unlike in-app `route(agentSession:)`, a click that arrives before any
    /// window is live (cold launch from the notification, or MCP background mode) queues the route URL;
    /// `WindowStatesManager.registerWindowState` drains it once a window registers.
    func route(notificationRoute route: AgentSessionDeepLinkRoute?) async {
        cancelSpotlightNavigation()
        guard let route else {
            NSApp?.activate(ignoringOtherApps: true)
            return
        }
        guard windowStatesManager.hasLinkDestination else {
            windowStatesManager.pendingURLs.append(route.url)
            AppWindowOpener.shared.requestWindowForQueuedURLs(in: windowStatesManager)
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
        cancelSpotlightNavigation()
        return await routeAgentSession(route, sourceURL: nil, canReadRunningTranscript: canReadRunningTranscript)
    }

    func routeLoadedAgentSession(sessionID: UUID) async {
        cancelSpotlightNavigation()
        await Self.routeLoadedAgentSession(sessionID: sessionID, resolve: { sessionID in
            await self.windowStatesManager.agentSessionLinkCandidates(
                forSessionIDs: [sessionID], includeLocation: false
            )[sessionID] ?? []
        }, isAvailable: { candidate in
            guard let window = self.window(presenting: candidate.windowID, workspaceID: candidate.workspaceID),
                  window.workspaceManager.isInitialized,
                  let workspace = window.workspaceManager.activeWorkspace else { return false }
            return workspace.composeTabs.contains {
                $0.id == candidate.tabID && $0.activeAgentSessionID == sessionID
            }
        }, prepareNavigation: { route in
            guard let window = self.window(presenting: route.windowID, workspaceID: route.workspaceID),
                  self.isReady(window) else { return }
            if window.promptManager.activeComposeTabID != route.tabID {
                await window.promptManager.switchComposeTab(route.tabID)
            }
        }, navigate: { route in
            guard let window = self.window(presenting: route.windowID, workspaceID: route.workspaceID),
                  window.promptManager.activeComposeTabID == route.tabID else { return }
            let background = MCPBackgroundModeCoordinator.shared
            Self.revealLoadedSession(
                minimized: window.nsWindow?.isMiniaturized == true,
                backgrounded: background.backgroundedWindowID == window.windowID,
                deminiaturize: { window.nsWindow?.deminiaturize(nil) },
                restore: background.restore, focus: window.focusWindowIfPossible
            )
        })
    }

    /// A live chat names the host it runs on, whose number differs from the ID of the window showing it.
    private static func presents(_ window: WindowState, routeID: Int?) -> Bool {
        window.agentModeViewModel.runtimeHost.route.identity.routeID == routeID
    }

    /// A window keeps its old host until its next project is ready, so the host alone can name two windows.
    private func window(presenting routeID: Int?, workspaceID: UUID) -> WindowState? {
        windowStatesManager.allWindows.first {
            !$0.isClosing && $0.workspaceManager.activeWorkspaceID == workspaceID && Self.presents($0, routeID: routeID)
        }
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
        resolve: (UUID) async -> [AgentSessionLinkEndpointCandidate],
        isAvailable: (AgentSessionLinkEndpointCandidate) async -> Bool,
        prepareNavigation: (AgentSessionDeepLinkRoute) async -> Void = { _ in },
        navigate: (AgentSessionDeepLinkRoute) async -> Void
    ) async {
        let matches = await resolve(sessionID)
        guard matches.count == 1, let candidate = matches.first, candidate.sessionID == sessionID,
              !candidate.isClosing, !candidate.isDeletionInProgress,
              candidate.eligibilityInput.hasLoadedPersistedState, !candidate.bindingTransitionInProgress,
              await isAvailable(candidate) else { return }
        let route = AgentSessionDeepLinkRoute(
            windowID: candidate.windowID, workspaceID: candidate.workspaceID,
            tabID: candidate.tabID, sessionID: sessionID
        )
        await prepareNavigation(route)
        // Switching tabs suspends. Never let an older badge click restore a binding replaced
        // during that suspension; the final check and focus have no intervening actor hop.
        let refreshed = await resolve(sessionID)
        guard refreshed.count == 1, let current = refreshed.first,
              current.windowID == candidate.windowID, current.workspaceID == candidate.workspaceID,
              current.tabID == candidate.tabID, current.sessionID == candidate.sessionID,
              current.persistentBindingGeneration == candidate.persistentBindingGeneration,
              current.bindingTransitionGeneration == candidate.bindingTransitionGeneration,
              current.restorationReadiness == candidate.restorationReadiness,
              !current.isClosing, !current.isDeletionInProgress,
              current.eligibilityInput.hasLoadedPersistedState, !current.bindingTransitionInProgress,
              await isAvailable(current) else { return }
        await navigate(route)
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
        guard isReady(targetWindow) else { return }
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

    private func isReady(_ window: WindowState) -> Bool {
        guard !window.isClosing, !Task.isCancelled, !windowStatesManager.isTerminating else { return false }
        return windowStatesManager.sceneHosts.contains { $0.readyState === window }
    }

    private func awaitLinkDestination(_ id: UUID, trace: WorkspaceRevealTrace? = nil) async {
        trace?.mark(.restoreStart)
        await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id)
        trace?.mark(.restoreEnd)
        await windowStatesManager.awaitInitialCatalogForWorkspaceRoutingIfNeeded(workspaceID: id)
        trace?.mark(.catalogReady)
    }

    private func linkDriftHandler(interactive: Bool = true) -> (@Sendable (UUID) async -> Void)? {
        guard interactive else { return nil }
        return { id in await self.reportChatLoadFailure(in: id) }
    }

    private func reportChatLoadFailure(in workspaceID: UUID) async {
        guard !Task.isCancelled, !windowStatesManager.isTerminating else { return }
        let window = windowStatesManager.findWindowState(showing: workspaceID) ?? windowStatesManager.allWindows.first { !$0.isClosing }
        window?.workspaceManager.setPendingWorkspaceSwitchBlockedNotice(.init(
            title: "Couldn\u{2019}t Open Chat",
            message: "This chat did not finish loading. Try the link again. If it still fails, the chat may have been moved or deleted."
        ))
    }

    private enum LinkClaim {
        case absent, refused, selected(WindowState)
    }

    /// Only narrow a saved carrier to a window after checking the live writer and exact tab evidence.
    private func claimLink(
        workspace: WorkspaceModel, windowID: Int?, tabID: UUID?, sessionID: UUID?, interactive: Bool = true
    ) async -> LinkClaim {
        let id = workspace.id
        let windows = windowStatesManager.allWindows.filter { !$0.isClosing }
        let active = windows.filter { $0.workspaceManager.activeWorkspaceID == id }
        if let sessionID {
            let evidence = await AgentSessionCarrierResolver.judgeLink(
                windows: windows, sessionID: sessionID, workspaceID: id, onDrift: linkDriftHandler(interactive: interactive)
            )
            guard evidence.agrees else { return .refused }
            if let owner = evidence.presenter {
                guard tabID == nil || owner.location.tab.id == tabID else { return .refused }
                return .selected(owner.location.window)
            }
        }
        // Without a tab, preserve frontmost workspace-only selection.
        guard let tabID else { return .absent }
        let exact = active.filter { window in
            guard let current = window.workspaceManager.activeWorkspace else { return false }
            return (current.composeTabs + current.stashedTabs.map(\.tab)).contains {
                $0.id == tabID && (sessionID == nil || $0.activeAgentSessionID == sessionID)
            }
        }
        if let match = exact.first(where: { $0.windowID == windowID }) { return .selected(match) }
        if exact.count == 1 { return .selected(exact[0]) }
        return exact.isEmpty ? .absent : .refused
    }

    private func routeSessionLookup(_ route: AgentSessionLookupDeepLinkRoute, sourceURL: URL, trace: WorkspaceRevealTrace) async {
        trace.mark(.entry)
        var outcome = WorkspaceRevealTrace.Point.stopped
        defer { trace.mark(outcome) }
        let id = route.workspaceID
        let sessionID = route.sessionID
        var refused = false
        func available() -> Bool {
            !refused && !Task.isCancelled && !windowStatesManager.isTerminating
        }
        guard available() else { return }
        guard windowStatesManager.hasLinkDestination else {
            windowStatesManager.pendingURLs.append(sourceURL)
            outcome = .queued
            return
        }
        trace.mark(.navigationStart)
        guard await windowStatesManager.workspaceNavigation.begin(id) else { return }
        defer { windowStatesManager.workspaceNavigation.end(id) }
        trace.mark(.route)
        await awaitLinkDestination(id, trace: trace)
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
        func carriers(tabID: UUID? = nil, includeWriters: Bool = true) async -> (agrees: Bool, presenter: AgentSessionCarrierResolver.RuntimeOwner?) {
            guard available() else { return (false, nil) }
            let windows = windowStatesManager.allWindows.filter { !$0.isClosing }
            let evidence = await AgentSessionCarrierResolver.judgeLink(
                windows: windows, sessionID: sessionID, workspaceID: id, tabID: tabID, includeRuntimeOwners: includeWriters, onDrift: linkDriftHandler()
            )
            refused = !evidence.agrees
            return evidence
        }
        func live(_ sessionID: UUID) async -> [AgentSessionLinkEndpointCandidate] {
            let evidence = await carriers()
            guard evidence.agrees else { return [] }
            // Two presentations can agree about one runtime. Only the current
            // writer can receive a focus request, never a stale window hint.
            if let owner = evidence.presenter {
                let viewModel = owner.location.window.agentModeViewModel
                let candidates = viewModel.agentSessionLinkCandidates(forSessionIDs: [sessionID], includeLocation: false)
                return (candidates[sessionID] ?? []).filter { $0.tabID == owner.location.tab.id }
            }
            return windowStatesManager.allWindows.filter { !$0.isClosing && $0.workspaceManager.activeWorkspaceID == id }.flatMap {
                $0.agentModeViewModel.agentSessionLinkCandidates(forSessionIDs: [sessionID], includeLocation: false)[sessionID] ?? []
            }
        }
        func hasPhysicalOpenCarrier(tabID: UUID, allowsReplicas: Bool) -> Bool {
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
        func hasOpenCarrier(tabID: UUID, presenter: WindowState? = nil) async -> Bool {
            // During hydration the destination itself can have a pending writer.
            // Keep checking the global placement while the runtime fences its commit.
            let evidence = await carriers(tabID: tabID, includeWriters: presenter != nil)
            guard evidence.agrees else { return false }
            let allowsReplicas = presenter != nil && evidence.presenter?.location.window === presenter
            return hasPhysicalOpenCarrier(tabID: tabID, allowsReplicas: allowsReplicas)
        }
        func raise(_ window: WindowState) {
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
        }
        func focus(_ window: WindowState, tabID: UUID, isRaised: Bool = false) async {
            guard showing(window), window.promptManager.activeComposeTabID == tabID,
                  await window.agentModeViewModel.runtimeHost.w25ActiveSessionID(forTabID: tabID) == sessionID else { return }
            if !isRaised { raise(window) }
            if route.interactionID != nil, showing(window), window.promptManager.activeComposeTabID == tabID,
               await window.agentModeViewModel.runtimeHost.w25ActiveSessionID(forTabID: tabID) == sessionID
            {
                window.agentModeViewModel.notificationAttention.revealRequests.send(tabID)
            }
        }
        func navigateExact(_ window: WindowState, tabID: UUID) async {
            let hasPrepared: Bool = if let prepared = window.agentModeViewModel.preparedSessionRuntimes {
                await prepared.hasPreparedRuntime(sessionID)
            } else {
                false
            }
            if hasPrepared {
                // The chat runs outside this window. A route that names its tab can show it or take it over.
                guard showing(window), await hasOpenCarrier(tabID: tabID),
                      let workspace = window.workspaceManager.activeWorkspace else { return }
                let result = await window.routeToAgentSession(
                    .init(workspaceID: id, tabID: tabID, sessionID: sessionID, interactionID: route.interactionID),
                    validatedWorkspace: workspace, canReadRunningTranscript: true
                )
                // A settled chat can start moving into its selected tab before the route reports success.
                let selected = window.promptManager.activeComposeTabID == tabID
                    && window.workspaceManager.activeAgentSessionID(forTabID: tabID, inWorkspaceID: id) == sessionID
                guard showing(window), result == .routed || selected else { return }
                raise(window)
                return
            }
            guard let original = window.workspaceManager.activeWorkspace,
                  await window.navigateAgentDeepLinkTab(
                      tabID, sessionID: sessionID, workspaceID: id, workspaceLink: true, trace: trace,
                      lookupIsCurrent: {
                          guard showing(window), let current = window.workspaceManager.activeWorkspace,
                                AgentSessionRuntimeHost.w25SameWorkspaceStorage(original, current),
                                hasPhysicalOpenCarrier(tabID: tabID, allowsReplicas: false)
                          else { return false }
                          let foreignClaim = AgentSessionRuntimeStore.shared.directory.entries(forSessionID: sessionID)
                              .contains { $0.scopeID != window.agentModeViewModel.runtimeSessionStore.id || $0.workspaceID != id }
                          return !foreignClaim
                      },
                      lookupIsCurrentAsync: {
                          guard showing(window), let current = window.workspaceManager.activeWorkspace,
                                AgentSessionRuntimeHost.w25SameWorkspaceStorage(original, current) else { return false }
                          let hasPreparedNow: Bool = if let prepared = window.agentModeViewModel.preparedSessionRuntimes {
                              await prepared.hasPreparedRuntime(sessionID)
                          } else {
                              false
                          }
                          return await hasOpenCarrier(tabID: tabID) && !hasPreparedNow
                      }
                  ) == .routed else { return }
            let final = await live(sessionID)
            let finalAgrees = await carriers().agrees
            let finalOpenCarrier = await hasOpenCarrier(tabID: tabID, presenter: window)
            let finalState = await window.agentModeViewModel.runtimeHost.w25SessionHydrationState(forTabID: tabID)
            let deletionInProgress = await AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
            let directReady = showing(window) && window.promptManager.activeComposeTabID == tabID
                && finalAgrees && finalOpenCarrier
                && finalState.map {
                    $0.activeSessionID == sessionID && $0.hasLoadedPersistedState && !$0.bindingTransitionInProgress
                } == true && !deletionInProgress
            guard directReady || (
                final.count == 1 && Self.presents(window, routeID: final.first?.windowID) && final.first?.tabID == tabID
                    && final.first?.eligibilityInput.hasLoadedPersistedState == true && final.first?.bindingTransitionInProgress == false
                    && final.first?.isDeletionInProgress == false
            ) else { return }
            await focus(window, tabID: tabID)
        }
        /// When only one window has this chat in an open tab, act like a click on that tab: raise the
        /// window and show the tab loading, instead of reading the chat before anything changes.
        func openUnloadedTab() async -> Bool {
            guard available(), let (window, tabID) = await unloadedOpenTab(workspaceID: id, sessionID: sessionID) else { return false }
            let vm = window.agentModeViewModel
            if let prepared = vm.preparedSessionRuntimes, await prepared.hasPreparedRuntime(sessionID) {
                await navigateExact(window, tabID: tabID)
                return true
            }
            // The tab switch starts in this same turn, so the previous chat's composer gets no input in between.
            raise(window)
            vm.tabIDsOpeningFromLink.insert(tabID)
            defer { vm.tabIDsOpeningFromLink.remove(tabID) }
            if window.promptManager.activeComposeTabID != tabID {
                await window.promptManager.switchComposeTab(tabID, trace: trace)
            }
            let session = await vm.ensureSessionReady(tabID: tabID, expectedWorkspaceID: id)
            guard showing(window), window.promptManager.activeComposeTabID == tabID else { return true }
            let hydrationState = await vm.runtimeHost.w25SessionHydrationState(for: session)
            if hydrationState.activeSessionID == sessionID, hydrationState.hasLoadedPersistedState, hydrationState.permitsBoundOperationAndSave {
                await focus(window, tabID: tabID, isRaised: true)
            } else if vm.ui.sharedSession.current == nil {
                await reportChatLoadFailure(in: id)
            }
            return true
        }
        func navigateLive() async -> Bool {
            trace.mark(.matchStart)
            let matches = await live(sessionID)
            trace.mark(.matchEnd)
            guard available() else { return true }
            guard !matches.isEmpty else { return false }
            guard matches.count == 1, let match = matches.first,
                  let window = self.window(presenting: match.windowID, workspaceID: id) else { return true }
            guard showing(window), !match.isDeletionInProgress, !match.bindingTransitionInProgress,
                  isReady(window), showing(window),
                  await hasOpenCarrier(tabID: match.tabID, presenter: match.eligibilityInput.hasLoadedPersistedState ? window : nil)
            else { return true }
            if !match.eligibilityInput.hasLoadedPersistedState {
                // A restored but unhydrated tab is already the exact carrier; do not redirect it.
                await navigateExact(window, tabID: match.tabID)
                return true
            }
            await Self.routeLoadedAgentSession(sessionID: sessionID, resolve: live, isAvailable: {
                guard Self.presents(window, routeID: $0.windowID), $0.workspaceID == id, showing(window) else { return false }
                return await hasOpenCarrier(tabID: match.tabID, presenter: window)
            }, prepareNavigation: { target in
                if window.promptManager.activeComposeTabID != target.tabID {
                    await window.promptManager.switchComposeTab(target.tabID, trace: trace)
                }
            }, navigate: { target in
                await focus(window, tabID: target.tabID)
            })
            return true
        }
        func canonicalWorkspace() async -> WorkspaceModel? {
            trace.mark(.resolveStart)
            defer { trace.mark(.resolveEnd) }
            let store = workspaceStore ?? AppDomainRuntimeComposition.shared.runtime.workspaceStore
            guard let snapshot = await store.readyCanonicalWorkspaceSnapshot(id), snapshot.health.acceptsMutations,
                  let workspace = try? WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                      documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL,
                      preserveUnreadableDocument: false
                  ), workspace.id == id, !workspace.isEphemeral, !workspace.composeTabsDecodeWasLossy,
                  workspace.consolidatedIntoWorkspaceID == nil else { return nil }
            return workspace
        }
        let canonical = route.opensWorkspace ? await canonicalWorkspace() : nil
        guard available(), !route.opensWorkspace || canonical != nil else { return }
        if windowStatesManager.allWindows.contains(where: { $0.hasRevealedWorkspace(id, after: trace.receipt) }) {
            outcome = .stale
            return
        }
        if await openUnloadedTab() { return }
        if await navigateLive() { return }
        let showingWindows = windowStatesManager.allWindows.filter(showing)
        if showingWindows.count == 1, let sole = showingWindows.first, isReady(sole),
           let active = sole.workspaceManager.activeWorkspace, !active.composeTabsDecodeWasLossy,
           let stash = active.stashedTabs.first(where: { $0.tab.activeAgentSessionID == sessionID }),
           active.stashedTabs.count(where: { $0.id == stash.id }) == 1,
           await hasOpenCarrier(tabID: stash.tab.id),
           await !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
        {
            await navigateExact(sole, tabID: stash.tab.id)
            return
        }
        let savedWorkspace = if let canonical { canonical } else { await canonicalWorkspace() }
        guard let workspace = savedWorkspace, available() else { return }
        trace.mark(.savedLookup)
        let saved = await AgentSavedSessionTargetLoader.load(
            sessionID: sessionID, workspaces: [workspace],
            readRecord: { try await AgentSessionDataService.shared.metadataRecordForSessionID($0, for: $1) },
            currentMetadata: { _ in nil }, currentWorkspace: { _ in workspace },
            isAvailable: { !Task.isCancelled }, isCurrent: { Self.matchesSavedCarrier($0, in: workspace) }
        )
        trace.mark(.savedLookupEnd)
        guard available() else { return }
        if await navigateLive() { return }
        guard case let .success(target) = saved,
              let current = await canonicalWorkspace(),
              Self.matchesSavedCarrier(target, in: current), available() else { return }
        if await navigateLive() { return }

        let claim = await claimLink(workspace: current, windowID: route.windowID, tabID: target.tab.id, sessionID: sessionID)
        if case .refused = claim { return }
        if case let .selected(window) = claim {
            guard available(), let latest = await canonicalWorkspace(), Self.matchesSavedCarrier(target, in: latest), showing(window) else { return }
            if await navigateLive() { return }
        }
        func matchingWindow() -> WindowState? {
            let matches = windowStatesManager.allWindows.filter { window in
                guard showing(window), let active = window.workspaceManager.activeWorkspace else { return false }
                return Self.matchesSavedCarrier(target, in: active)
            }
            if case let .selected(window) = claim { return matches.first { $0 === window } }
            return matches.first { $0.windowID == route.windowID } ?? (matches.count == 1 ? matches.first : nil)
        }
        let window: WindowState
        if let existing = matchingWindow() {
            window = existing
        } else {
            guard case .absent = claim, windowStatesManager.findWindowState(showing: id) == nil else { return }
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
                      let latest = await canonicalWorkspace(), eligible(opened),
                      Self.matchesSavedCarrier(target, in: latest) else { return }
                guard await carriers().agrees,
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
        if await openUnloadedTab() { return }
        if await navigateLive() { return }
        guard isReady(window), showing(window), let active = window.workspaceManager.activeWorkspace,
              Self.matchesSavedCarrier(target, in: active) else { return }
        await navigateExact(window, tabID: target.tab.id)
    }

    /// The one open tab, in the one window showing the project, that names a chat this window has not loaded.
    private func unloadedOpenTab(workspaceID: UUID, sessionID: UUID) async -> (window: WindowState, tabID: UUID)? {
        let open = windowStatesManager.allWindows.filter { !$0.isClosing }
        let windows = open.filter { $0.workspaceManager.activeWorkspaceID == workspaceID }
        guard windows.count == 1, let window = windows.first, isReady(window), !window.hasUnfinishedRestoreExecution else { return nil }
        let manager = window.workspaceManager, vm = window.agentModeViewModel
        guard manager.isInitialized, !manager.isSwitchingWorkspace, manager.activeWorkspaceSwitch == nil,
              let workspace = manager.activeWorkspace, !workspace.composeTabsDecodeWasLossy,
              let tabID = workspace.composeTabs.first(where: { $0.activeAgentSessionID == sessionID })?.id,
              (workspace.composeTabs + workspace.stashedTabs.map(\.tab)).count(where: { $0.id == tabID || $0.activeAgentSessionID == sessionID }) == 1 else { return nil }
        guard await AgentSessionCarrierResolver.judge(windows: open, sessionID: sessionID, workspaceID: workspaceID).agrees,
              await !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID) else { return nil }
        if let prepared = vm.preparedSessionRuntimes, await prepared.hasPreparedRuntime(sessionID) {
            // The live chat must belong to this tab. Otherwise the slower routes check its saved file.
            return AgentWindowSessionProjection.canPresent(vm, tabID: tabID, expectedSessionID: sessionID) ? (window, tabID) : nil
        }
        if let state = await vm.runtimeHost.w25SessionHydrationState(forTabID: tabID) {
            // Only the slower routes retry an interrupted load.
            guard state.activeSessionID == sessionID, !state.hasLoadedPersistedState, !state.bindingTransitionInProgress,
                  !state.isInterruptedRestoration else { return nil }
        }
        return (window, tabID)
    }

    private nonisolated static func matchesSavedCarrier(_ target: AgentSavedSessionTargetLoader.Target, in workspace: WorkspaceModel) -> Bool {
        guard !workspace.composeTabsDecodeWasLossy, AgentSessionRuntimeHost.w25SameWorkspaceStorage(target.workspace, workspace),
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
              vm.ui.sharedSession.current == nil, vm.ui.sharedSession.unavailableTabID != tab,
              let carrier = manager.uniqueSessionCarrier(tabID: tab), carrier.workspaceID == id,
              carrier.stashedTabID == nil, carrier.tab.activeAgentSessionID == session,
              manager.sessionCarriers(sessionIDs: [session]).count == 1,
              vm.ownerValidatedSessionIndex[session]?.tabID == tab,
              let composerSnapshot = vm.composerSessionSnapshot(for: tab),
              composerSnapshot.isOwnedByCurrentViewModel,
              !composerSnapshot.bindingTransitionInProgress,
              composerSnapshot.operationAdmissionFailureMessage == nil,
              vm.ui.composer.props.currentTabID == tab,
              let submit = vm.ui.composer.props.submitTarget, submit.tabID == tab,
              submit.expectedSourceAgentSessionID == session,
              submit.expectedWriterIdentity?.scopeID == vm.runtimeSessionStore.id,
              submit.expectedWriterIdentity?.workspaceID == id,
              let hydratedBinding = vm.activeTranscriptPresentation.hydratedPersistentBinding,
              hydratedBinding == submit.expectedPersistentBindingIdentity,
              vm.activeTranscriptPresentation.hydratedBindingTransitionGeneration == submit.expectedBindingTransitionGeneration
        else { return nil }
        let directory = AgentSessionRuntimeStore.shared.directory
        if let entry = directory.uniqueEntry(forSessionID: session, workspaceID: id) {
            guard entry.scopeID == vm.runtimeSessionStore.id,
                  entry.tabID == tab,
                  entry.hasLoadedPersistedState,
                  entry.incarnationID == submit.expectedWriterIdentity?.incarnationID,
                  entry.bindingTransitionGeneration == submit.expectedBindingTransitionGeneration
            else { return nil }
        } else if directory.entries(forSessionID: session).contains(where: {
            $0.scopeID != vm.runtimeSessionStore.id || $0.isConflicting
        }) {
            return nil
        }
        return target
    }

    func receiveOpenURLs(_ urls: [URL], trace: WorkspaceRevealTrace) -> WindowState? {
        cancelSpotlightNavigation()
        guard urls.count == 1, !windowStatesManager.isTerminating, !windowStatesManager.isLoadingWindowRestoreSnapshot,
              !MCPBackgroundModeCoordinator.shared.isBackgrounded,
              case let .route(.workspace(route)) = AppDeepLinkRoute.parse(url: urls[0]),
              !windowStatesManager.restoreCoordinator.hasPendingSlotPotentiallyMatching(workspaceID: route.workspaceID) else { return nil }
        return Self.revealDisplayedWorkspace(
            urls[0],
            windows: windowStatesManager.allWindows,
            navigation: windowStatesManager.workspaceNavigation,
            attached: { window in
                window.nsWindow != nil && self.windowStatesManager.sceneHosts.contains { $0.readyState === window }
            }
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

    /// Shows a workspace the user picked inside the app. A link with no window to land in is queued
    /// behind a chooser window; this opens the workspace's own window directly instead.
    func openWorkspace(_ workspaceID: UUID) async -> Bool {
        cancelSpotlightNavigation()
        await routeWorkspace(
            WorkspaceDeepLinkRoute(workspaceID: workspaceID), sourceURL: nil, trace: WorkspaceRevealTrace(), revealed: nil
        )
        return windowStatesManager.allWindows.contains {
            !$0.isClosing && $0.workspaceManager.activeWorkspaceID == workspaceID
        }
    }

    /// Shows one exact chat of a project that no window shows. Unlike a link, it never falls back to
    /// another tab, never switches a window that shows something else, and calls `show` only on success.
    func revealPresence(
        _ route: WorkspaceDeepLinkRoute, isCurrent: @escaping @MainActor () -> Bool,
        show: @escaping @MainActor (OperatorPresenceCoordinator.Showing) -> Void
    ) async {
        await routeWorkspace(route, sourceURL: nil, trace: WorkspaceRevealTrace(), revealed: nil, presence: (isCurrent, show))
    }

    private func routeWorkspace(
        _ route: WorkspaceDeepLinkRoute, sourceURL: URL?, trace: WorkspaceRevealTrace, revealed: WindowState?,
        presence: (isCurrent: @MainActor () -> Bool, show: @MainActor (OperatorPresenceCoordinator.Showing) -> Void)? = nil
    ) async {
        // A link that names one unloaded chat exactly must not wait here for that chat before it raises the window.
        if revealed == nil, let sourceURL, let sessionID = route.sessionID, windowStatesManager.hasLinkDestination,
           let tab = await unloadedOpenTab(workspaceID: route.workspaceID, sessionID: sessionID), tab.tabID == route.tabID,
           let components = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false),
           let lookup = AgentSessionLookupDeepLinkRoute(components, opensWorkspace: true)
        {
            await routeSessionLookup(lookup, sourceURL: sourceURL, trace: trace)
            return
        }
        trace.mark(.entry, fields: ["immediate": revealed == nil ? 0 : 1])
        var outcome = WorkspaceRevealTrace.Point.stopped
        defer { trace.mark(outcome) }
        let id = route.workspaceID
        func isCurrent() -> Bool {
            !windowStatesManager.isTerminating && !Task.isCancelled && presence?.isCurrent() != false
        }
        if revealed == nil {
            guard isCurrent() else { return }
            if let sourceURL, !windowStatesManager.hasLinkDestination {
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
        await awaitLinkDestination(id, trace: trace)
        guard isCurrent() else { return }

        var claim = LinkClaim.absent
        func displaysRoute(_ window: WindowState) -> Bool {
            guard let tabID = route.tabID, window.promptManager.activeComposeTabID == tabID else { return false }
            return route.sessionID == nil || window.agentModeViewModel.isAgentSessionDisplayed(tabID: tabID, sessionID: route.sessionID)
        }
        /// Another window took the project. A presence reveal must neither switch nor duplicate it.
        func isTaken(besides opened: WindowState? = nil) -> Bool {
            presence != nil && windowStatesManager.allWindows.contains {
                $0 !== opened && !$0.isClosing && $0.workspaceManager.activeWorkspaceID == id
            }
        }
        func isShowing(_ window: WindowState) -> Bool {
            window.isSettledShowingWorkspace(id)
        }
        func matchingWindow() async -> WindowState? {
            guard let window = await matchingWorkspaceWindow(), presence == nil || displaysRoute(window) else { return nil }
            return window
        }
        func matchingWorkspaceWindow() async -> WindowState? {
            trace.mark(.matchStart)
            defer { trace.mark(.matchEnd) }
            guard !windowStatesManager.isLoadingWindowRestoreSnapshot else { return nil }
            if let sessionID = route.sessionID, let tabID = route.tabID {
                let evidence = await AgentSessionCarrierResolver.judge(
                    windows: windowStatesManager.allWindows, sessionID: sessionID, workspaceID: id, tabID: tabID
                )
                if let owner = evidence.presenter,
                   isShowing(owner.location.window), !owner.location.window.hasUnfinishedRestoreExecution
                {
                    return owner.location.window
                }
            }
            if case let .selected(window) = claim {
                return isShowing(window) && windowStatesManager.window(withID: window.windowID) === window ? window : nil
            }
            let ordered = NSApp?.orderedWindows ?? []
            var positions: [ObjectIdentifier: Int] = [:]
            for (index, window) in ordered.enumerated() {
                let key = ObjectIdentifier(window.sheetParent ?? window)
                if positions[key] == nil { positions[key] = index }
            }
            return Self.preferredWorkspaceWindow(windowStatesManager.allWindows) { window in
                guard isShowing(window), !window.hasUnfinishedRestoreExecution, let native = window.nsWindow else { return nil }
                return (displaysRoute(window) ? 0 : 1, positions[ObjectIdentifier(native)] ?? Int.max, window.windowID)
            }
        }

        func resolve() async -> WorkspaceModel? {
            trace.mark(.resolveStart)
            defer { trace.mark(.resolveEnd) }
            let store = workspaceStore ?? AppDomainRuntimeComposition.shared.runtime.workspaceStore
            guard let snapshot = await store.readyCanonicalWorkspaceSnapshot(id), snapshot.health.acceptsMutations,
                  let workspace = try? WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                      documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL
                  ), workspace.id == id, !workspace.isEphemeral, workspace.consolidatedIntoWorkspaceID == nil,
                  !workspace.composeTabsDecodeWasLossy, isCurrent() else { return nil }
            return workspace
        }
        if let revealed {
            // Never switch back or refocus after the user moved on during the canonical read.
            guard await resolve() != nil else { return }
            outcome = .immediateDone
            guard let tab = route.tabID else { return }
            guard Self.displayedWorkspace(route, windows: windowStatesManager.allWindows) === revealed,
                  !revealed.promptManager.isSwitchingComposeTab, await matchingWindow() === revealed
            else {
                outcome = .stale
                return
            }
            let result = await revealed.navigateAgentDeepLinkTab(tab, sessionID: route.sessionID, workspaceID: id, workspaceLink: true, trace: trace)
            trace.mark(result == .routed ? .hintApplied : .hintFailed)
            return
        }
        guard let workspace = await resolve() else { return }
        claim = await claimLink(workspace: workspace, windowID: nil, tabID: route.tabID, sessionID: route.sessionID, interactive: presence == nil)
        if case .refused = claim { return }
        if case .selected = claim, await resolve() == nil { return }
        // A window opened only for this presence reveal, until it has shown the chat.
        var unshown: WindowState?
        await Self.routeWorkspaceTarget(resolve: { workspace }, matchingWindow: matchingWindow, open: { (workspace: WorkspaceModel) -> WindowState? in
            guard case .absent = claim, windowStatesManager.findWindowState(showing: id) == nil else { return nil }
            trace.mark(.openStart)
            guard !windowStatesManager.isTerminating, let opened = try? await windowStatesManager.openNewMainWindow(
                matchingRestoreWorkspaceID: id, admitDispatch: isCurrent
            ) else { return nil }
            var claimed = false
            defer { if !claimed { opened.discardUnusedNavigationWindow() } }
            trace.mark(.opened)
            await opened.awaitWorkspaceRoutingReadiness()
            trace.mark(.ready)
            trace.mark(.restoreStart)
            await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id, openedWindowID: opened.windowID)
            trace.mark(.restoreEnd)
            guard isCurrent(), !opened.isClosing, windowStatesManager.allWindows.contains(where: { $0 === opened }) else { return nil }
            if let existing = await matchingWindow() {
                claimed = existing === opened
                return existing
            }
            if isTaken(besides: opened) { return nil }
            if !isShowing(opened) {
                if opened.workspaceManager.activeWorkspace != nil {
                    return nil
                }
                trace.mark(.switchStart)
                let switched = await opened.workspaceManager.requestWorkspaceSwitch(
                    to: workspace, saveState: true, reason: "workspaceDeepLink", silent: true, isCurrent: presence?.isCurrent
                ).didSwitch
                trace.mark(.switchEnd)
                guard switched else { return nil }
                if presence != nil { unshown = opened }
            }
            claimed = true
            return opened
        }, show: { target in
            guard isReady(target), isShowing(target), isCurrent() else { return }
            if let presence {
                guard let tabID = route.tabID, target.workspaceManager.activeWorkspace?.composeTabs.contains(where: {
                    $0.id == tabID && $0.activeAgentSessionID == route.sessionID
                }) == true else { return }
                let result = await target.navigateAgentDeepLinkTab(
                    tabID, sessionID: route.sessionID, workspaceID: id, workspaceLink: true,
                    focusIntent: .preservesLiveText, trace: trace, lookupIsCurrent: presence.isCurrent
                )
                guard result == .routed, isCurrent(), isShowing(target), displaysRoute(target) else { return }
                presence.show(.init(windowID: target.windowID) {
                    let shared = target.agentModeViewModel.ui.sharedSession
                    guard isCurrent(), isShowing(target), displaysRoute(target),
                          shared.unavailableTabID != tabID, shared.current?.tabID != tabID else { return nil }
                    return WindowOperatorPresence.unblocked(target)
                })
                unshown = nil
                outcome = .revealReturned
                return
            }
            outcome = await presentWorkspace(route, in: target, trace: trace, isShowing: isShowing) {
                Self.reveal(target, trace: trace, immediate: false)
            }
        })
        // Away can also arrive after the switch commits. Leave the project before giving the window back.
        if let unshown, !isCurrent(), !windowStatesManager.isTerminating {
            if isShowing(unshown) {
                _ = await unshown.workspaceManager.requestExitToEmptyWorkspace(reason: "presenceSuperseded", silent: true)
            }
            unshown.discardUnusedNavigationWindow()
        }
    }

    @discardableResult
    func presentWorkspace(
        _ route: WorkspaceDeepLinkRoute, in target: WindowState, trace: WorkspaceRevealTrace,
        isShowing: (WindowState) -> Bool, reveal: @MainActor () -> Void
    ) async -> WorkspaceRevealTrace.Point {
        // The per-workspace navigation slot is held through the entire switch.
        let id = route.workspaceID
        if target.hasRevealedWorkspace(id, after: trace.receipt) { return .stale }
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
        resolve: () async -> Workspace?, matchingWindow: () async -> Window?,
        waitForRestore: () async -> Bool = { false },
        open: (Workspace) async -> Window?, show: (Window) async -> Void
    ) async {
        guard let workspace = await resolve(), !Task.isCancelled else { return }
        var existing = await matchingWindow()
        if existing == nil, await waitForRestore() {
            existing = await matchingWindow()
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
        if sourceURL == nil, !windowStatesManager.hasLinkDestination {
            // In-app demand has no URL to replay. Stay in this navigation slot until identification.
            await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: route.workspaceID)
        }
        guard windowStatesManager.hasLinkDestination else {
            if let sourceURL {
                windowStatesManager.pendingURLs.append(sourceURL)
                NSApp?.activate(ignoringOtherApps: true)
            }
            return .workspaceUnavailable
        }

        await awaitLinkDestination(route.workspaceID)
        guard !windowStatesManager.isTerminating, !Task.isCancelled else { return .workspaceUnavailable }
        func resolveWorkspace() async -> WorkspaceModel? {
            let store = workspaceStore ?? AppDomainRuntimeComposition.shared.runtime.workspaceStore
            guard let snapshot = await store.readyCanonicalWorkspaceSnapshot(route.workspaceID), snapshot.health.acceptsMutations,
                  let workspace = try? WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                      documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL, preserveUnreadableDocument: false
                  ), workspace.id == route.workspaceID, workspace.consolidatedIntoWorkspaceID == nil else { return nil }
            return workspace
        }
        return await Self.routeAgentSessionTarget(route, candidates: { () async -> [AgentSessionCandidate<WindowState>] in
            guard !self.windowStatesManager.isTerminating else { return [] }
            let windows = self.windowStatesManager.allWindows.filter { !$0.isClosing }
            // A notification's window is a hint. Resolve the exact live binding
            // before focusing or switching anything, including after a catalog await.
            if let sessionID = route.sessionID {
                let evidence = await AgentSessionCarrierResolver.judgeLink(
                    windows: windows, sessionID: sessionID, workspaceID: route.workspaceID, tabID: route.tabID, onDrift: self.linkDriftHandler()
                )
                guard evidence.agrees else { return [] }
                if let owner = evidence.presenter {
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
        }, resolveWorkspace: resolveWorkspace, navigate: { window, workspace in
            guard isReady(window) else { return .workspaceUnavailable }
            return await window.routeToAgentSession(route, validatedWorkspace: workspace, canReadRunningTranscript: canReadRunningTranscript)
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
        candidates: () async -> [AgentSessionCandidate<Window>],
        resolveWorkspace: () async -> WorkspaceModel?,
        navigate: (Window, WorkspaceModel) async -> AgentSessionRouteResult
    ) async -> AgentSessionRouteResult {
        var snapshot = await candidates()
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
            snapshot = await candidates()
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

    // MARK: - Core Spotlight Exact Routing

    func cancelSpotlightNavigation() {
        spotlightRequestGeneration &+= 1
        spotlightRequestCancel?()
        spotlightRequestCancel = nil
        spotlightCancellationObservers.removeAll()
        observedSpotlightWorkspaceSwitchWindowIDs.removeAll()
    }

    func receiveSpotlightItem(_ itemID: SpotlightWindowItemID) {
        cancelSpotlightNavigation()
        let generation = spotlightRequestGeneration
        installSpotlightCancellationObservers(for: generation)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await executeSpotlightItem(itemID, generation: generation)
        }
        spotlightRequestCancel = { task.cancel() }
    }

    @discardableResult
    func routeSpotlightItem(_ itemID: SpotlightWindowItemID) async -> SpotlightRouteOutcome {
        cancelSpotlightNavigation()
        let generation = spotlightRequestGeneration
        installSpotlightCancellationObservers(for: generation)
        let task = Task { @MainActor [weak self] () -> SpotlightRouteOutcome in
            guard let self else { return .cancelled }
            return await executeSpotlightItem(itemID, generation: generation)
        }
        spotlightRequestCancel = { task.cancel() }
        return await task.value
    }

    private func installSpotlightCancellationObservers(for generation: UInt64) {
        spotlightCancellationObservers.removeAll()
        observedSpotlightWorkspaceSwitchWindowIDs.removeAll()

        spotlightNotificationCenter.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                guard let self, spotlightRequestGeneration == generation else { return }
                cancelSpotlightNavigation()
            }
            .store(in: &spotlightCancellationObservers)

        spotlightNotificationCenter.publisher(for: NSWindow.didBecomeKeyNotification)
            .sink { [weak self] notification in
                guard let self, spotlightRequestGeneration == generation,
                      let nsWindow = notification.object as? NSWindow,
                      windowStatesManager.allWindows.contains(where: { $0.nsWindow === nsWindow }),
                      spotlightUserFocusCheck(nsWindow)
                else { return }
                cancelSpotlightNavigation()
            }
            .store(in: &spotlightCancellationObservers)

        let handleUserTabNavigation: (Notification, Bool) -> Void = { [weak self] notification, requireUserInitiatedFlag in
            guard let self, spotlightRequestGeneration == generation,
                  let windowID = notification.userInfo?["windowID"] as? Int,
                  windowStatesManager.indexedRegisteredWindow(withID: windowID) != nil
            else { return }
            if requireUserInitiatedFlag, (notification.userInfo?["userInitiated"] as? Bool) != true {
                return
            }
            cancelSpotlightNavigation()
        }
        let centers: [NotificationCenter] = spotlightNotificationCenter === NotificationCenter.default
            ? [NotificationCenter.default]
            : [NotificationCenter.default, spotlightNotificationCenter]
        for center in centers {
            center.publisher(for: .activeComposeTabChanged)
                .sink { handleUserTabNavigation($0, true) }
                .store(in: &spotlightCancellationObservers)
            center.publisher(for: .composerActivationRequested)
                .sink { handleUserTabNavigation($0, false) }
                .store(in: &spotlightCancellationObservers)
        }

        attachSpotlightWorkspaceSwitchObservers(for: generation)
    }

    private func attachSpotlightWorkspaceSwitchObservers(for generation: UInt64) {
        guard spotlightRequestGeneration == generation else { return }
        for window in windowStatesManager.allWindows where !window.isClosing {
            guard observedSpotlightWorkspaceSwitchWindowIDs.insert(window.windowID).inserted else { continue }
            window.workspaceManager.$activeWorkspaceSwitch.dropFirst()
                .sink { [weak self] activity in
                    guard let self, spotlightRequestGeneration == generation,
                          let activity, activity.reason != "restore"
                    else { return }
                    cancelSpotlightNavigation()
                }
                .store(in: &spotlightCancellationObservers)
        }
    }

    private func isSpotlightRequestCurrent(_ generation: UInt64) -> Bool {
        !Task.isCancelled && !windowStatesManager.isTerminating && spotlightRequestGeneration == generation
    }

    private func reconcileSpotlightStaleHitIfCurrent(_ itemID: SpotlightWindowItemID, generation: UInt64) {
        guard isSpotlightRequestCurrent(generation) else { return }
        onSpotlightStaleHit?(itemID)
    }

    private func executeSpotlightItem(
        _ itemID: SpotlightWindowItemID,
        generation: UInt64
    ) async -> SpotlightRouteOutcome {
        defer {
            if spotlightRequestGeneration == generation {
                spotlightRequestCancel = nil
                spotlightCancellationObservers.removeAll()
                observedSpotlightWorkspaceSwitchWindowIDs.removeAll()
            }
        }

        let outcome: SpotlightRouteOutcome = switch itemID {
        case let .window(sceneID, workspaceID):
            await executeSpotlightWindowHit(
                itemID: itemID,
                sceneID: sceneID,
                workspaceID: workspaceID,
                generation: generation
            )
        case let .agent(sceneID, workspaceID, tabID, sessionID):
            await executeSpotlightAgentHit(
                itemID: itemID,
                sceneID: sceneID,
                workspaceID: workspaceID,
                tabID: tabID,
                sessionID: sessionID,
                generation: generation
            )
        }
        spotlightLogger.info(
            "operation=route kind=\(itemID.kindLogLabel, privacy: .public) outcome=\(outcome.logLabel, privacy: .public)"
        )
        return outcome
    }

    private func executeSpotlightWindowHit(
        itemID: SpotlightWindowItemID,
        sceneID: UUID,
        workspaceID: UUID,
        generation: UInt64
    ) async -> SpotlightRouteOutcome {
        guard isSpotlightRequestCurrent(generation) else { return .cancelled }
        await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: workspaceID)
        guard isSpotlightRequestCurrent(generation) else { return .cancelled }
        attachSpotlightWorkspaceSwitchObservers(for: generation)
        guard let target = eligibleSpotlightWindow(sceneID: sceneID, workspaceID: workspaceID) else {
            reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
            return .stale
        }
        // Window hits preserve the selected tab and go directly to reveal.
        guard isSpotlightRequestCurrent(generation),
              eligibleSpotlightWindow(sceneID: sceneID, workspaceID: workspaceID) === target
        else { return .cancelled }
        revealSpotlightTargetWindow(target, workspaceID: workspaceID, tabID: nil)
        return .revealed
    }

    private func executeSpotlightAgentHit(
        itemID: SpotlightWindowItemID,
        sceneID: UUID,
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID,
        generation: UInt64
    ) async -> SpotlightRouteOutcome {
        guard isSpotlightRequestCurrent(generation) else { return .cancelled }
        if await spotlightDeletionRegistry.isPermanentlyDeleted(sessionID: sessionID) {
            reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
            return .stale
        }
        if await spotlightDeletionRegistry.isDeletionInProgress(sessionID: sessionID) {
            return .blockedByDeletion
        }

        guard await windowStatesManager.workspaceNavigation.begin(workspaceID) else {
            return .cancelled
        }
        defer { windowStatesManager.workspaceNavigation.end(workspaceID) }
        guard isSpotlightRequestCurrent(generation) else { return .cancelled }

        await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: workspaceID)
        guard isSpotlightRequestCurrent(generation) else { return .cancelled }
        attachSpotlightWorkspaceSwitchObservers(for: generation)
        if await spotlightDeletionRegistry.isPermanentlyDeleted(sessionID: sessionID) {
            reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
            return .stale
        }
        if await spotlightDeletionRegistry.isDeletionInProgress(sessionID: sessionID) {
            return .blockedByDeletion
        }

        guard let targetWindow = eligibleSpotlightWindow(sceneID: sceneID, workspaceID: workspaceID),
              let originalWorkspace = targetWindow.workspaceManager.activeWorkspace,
              !originalWorkspace.composeTabsDecodeWasLossy,
              hasExactOpenSpotlightBinding(
                  in: targetWindow,
                  sceneID: sceneID,
                  workspaceID: workspaceID,
                  tabID: tabID,
                  sessionID: sessionID
              )
        else {
            reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
            return .stale
        }

        let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        let evidence = await AgentSessionCarrierResolver.judge(
            windows: liveWindows, sessionID: sessionID, workspaceID: workspaceID
        )

        if let presenter = evidence.presenter {
            // Writer lives in a different scene or tab: this hit is stale and must not reveal anything.
            guard presenter.location.window === targetWindow,
                  presenter.location.window.sceneID == sceneID,
                  presenter.location.tab.id == tabID
            else {
                reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
                return .stale
            }

            return await routeLoadedSpotlightAgent(
                itemID: itemID,
                targetWindow: targetWindow,
                sceneID: sceneID,
                workspaceID: workspaceID,
                tabID: tabID,
                sessionID: sessionID,
                generation: generation
            )
        }

        // Empty live presenter: verify uncontested open binding + writer absence or own unhydrated runtime.
        let physical = await AgentSessionCarrierResolver.judge(
            windows: liveWindows, sessionID: sessionID, workspaceID: workspaceID, includeRuntimeOwners: false
        )
        guard physical.agrees,
              !physical.census.replicatedSessionIDs.contains(sessionID),
              physical.census.rows.count == 1,
              physical.census.rows[0].window === targetWindow,
              physical.census.rows[0].tab.id == tabID,
              physical.census.rows[0].stashedTabID == nil
        else {
            return .ambiguous
        }

        let hasManagerPrepared = await windowStatesManager.hasPreparedRuntime(sessionID)
        let hasWindowPrepared = if let prepared = targetWindow.agentModeViewModel.preparedSessionRuntimes {
            await prepared.hasPreparedRuntime(sessionID)
        } else { false }
        guard !hasManagerPrepared, !hasWindowPrepared else { return .unavailable }

        switch await windowStatesManager.agentRuntimeStore.w25EvaluateSpotlightPreHydration(
            sessionID: sessionID,
            workspaceID: workspaceID,
            tabID: tabID,
            targetScope: targetWindow.agentModeViewModel.runtimeSessionStore,
            otherScopes: liveWindows.filter { $0 !== targetWindow }.map(\.agentModeViewModel.runtimeSessionStore)
        ) {
        case .proceed: break
        case .stale:
            reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
            return .stale
        case .unavailable: return .unavailable
        case .ambiguous: return .ambiguous
        }

        #if DEBUG
            if let hook = test_spotlightBeforeHydrationHook {
                await hook(itemID)
                guard isSpotlightRequestCurrent(generation) else { return .cancelled }
            }
        #endif
        let routeResult = await targetWindow.navigateAgentDeepLinkTab(
            tabID,
            sessionID: sessionID,
            workspaceID: workspaceID,
            workspaceLink: true,
            focusIntent: .preservesLiveText,
            lookupIsCurrent: { [weak self, weak targetWindow] in
                guard let self, let targetWindow else { return false }
                return isSpotlightHydrationCurrentSync(
                    generation: generation, targetWindow: targetWindow, originalWorkspace: originalWorkspace,
                    sceneID: sceneID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID
                )
            },
            lookupIsCurrentAsync: { [weak self, weak targetWindow] in
                guard let self, let targetWindow else { return false }
                return await isSpotlightHydrationCurrent(
                    generation: generation, targetWindow: targetWindow, originalWorkspace: originalWorkspace,
                    sceneID: sceneID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID
                )
            }
        )

        guard isSpotlightRequestCurrent(generation) else { return .cancelled }
        if await spotlightDeletionRegistry.isPermanentlyDeleted(sessionID: sessionID) {
            reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
            return .stale
        }
        if await spotlightDeletionRegistry.isDeletionInProgress(sessionID: sessionID) {
            return .blockedByDeletion
        }

        let currentActiveSessionID = await targetWindow.agentModeViewModel.runtimeHost.w25ActiveSessionID(forTabID: tabID)
        let hasExactBinding = hasExactOpenSpotlightBinding(
            in: targetWindow, sceneID: sceneID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID
        )
        guard routeResult == .routed,
              eligibleSpotlightWindow(sceneID: sceneID, workspaceID: workspaceID) === targetWindow,
              hasExactBinding,
              targetWindow.promptManager.activeComposeTabID == tabID,
              currentActiveSessionID == sessionID
        else {
            if !hasExactBinding {
                reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
                return .stale
            }
            return .unavailable
        }

        let finalWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        let finalEvidence = await AgentSessionCarrierResolver.judge(
            windows: finalWindows, sessionID: sessionID, workspaceID: workspaceID, tabID: tabID
        )
        guard let finalPresenter = finalEvidence.presenter,
              finalPresenter.location.window === targetWindow,
              finalPresenter.location.window.sceneID == sceneID
        else { return .unavailable }
        let finalHydration = await targetWindow.agentModeViewModel.runtimeHost.w25SessionHydrationState(
            for: finalPresenter.session
        )
        guard finalHydration.hasLoadedPersistedState, !finalHydration.bindingTransitionInProgress else {
            return .unavailable
        }

        guard isSpotlightRequestCurrent(generation),
              eligibleSpotlightWindow(sceneID: sceneID, workspaceID: workspaceID) === targetWindow
        else { return .cancelled }

        revealSpotlightTargetWindow(targetWindow, workspaceID: workspaceID, tabID: tabID)
        return .revealed
    }

    private func routeLoadedSpotlightAgent(
        itemID: SpotlightWindowItemID,
        targetWindow: WindowState,
        sceneID: UUID,
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID,
        generation: UInt64
    ) async -> SpotlightRouteOutcome {
        var didReveal = false

        func isBindingCurrent(_ targetSessionID: UUID = sessionID) async -> Bool {
            guard isSpotlightRequestCurrent(generation),
                  await !spotlightDeletionRegistry.isPermanentlyDeleted(sessionID: targetSessionID),
                  await !spotlightDeletionRegistry.isDeletionInProgress(sessionID: targetSessionID),
                  eligibleSpotlightWindow(sceneID: sceneID, workspaceID: workspaceID) === targetWindow,
                  hasExactOpenSpotlightBinding(
                      in: targetWindow, sceneID: sceneID, workspaceID: workspaceID,
                      tabID: tabID, sessionID: targetSessionID
                  )
            else { return false }
            return true
        }

        func resolvePresenterCandidates(_ targetSessionID: UUID) async -> [AgentSessionLinkEndpointCandidate] {
            guard await isBindingCurrent(targetSessionID) else { return [] }
            let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
            let evidence = await AgentSessionCarrierResolver.judge(
                windows: liveWindows, sessionID: targetSessionID, workspaceID: workspaceID, tabID: tabID
            )
            guard let presenter = evidence.presenter,
                  presenter.location.window === targetWindow,
                  presenter.location.window.sceneID == sceneID
            else { return [] }
            if let liveSnapshot = await targetWindow.agentModeViewModel.runtimeHost.w25_tabSessionSnapshot(forTabID: tabID) {
                targetWindow.agentModeViewModel.w25_applyTabSessionSnapshot(liveSnapshot)
            }
            let candidates = targetWindow.agentModeViewModel.agentSessionLinkCandidates(
                forSessionIDs: [targetSessionID], includeLocation: false
            )[targetSessionID] ?? []
            return candidates.filter {
                Self.presents(targetWindow, routeID: $0.windowID) && $0.workspaceID == workspaceID
                    && $0.tabID == tabID && $0.sessionID == targetSessionID
            }
        }

        await Self.routeLoadedAgentSession(
            sessionID: sessionID,
            resolve: resolvePresenterCandidates,
            isAvailable: { candidate in
                guard await isBindingCurrent() else { return false }
                return Self.presents(targetWindow, routeID: candidate.windowID) && candidate.workspaceID == workspaceID
                    && candidate.tabID == tabID && candidate.sessionID == sessionID
            },
            prepareNavigation: { route in
                guard await isBindingCurrent() else { return }
                #if DEBUG
                    if let hook = self.test_spotlightBeforeTabSwitchHook {
                        await hook(itemID)
                        guard await isBindingCurrent() else { return }
                    }
                #endif
                if targetWindow.promptManager.activeComposeTabID != route.tabID {
                    await targetWindow.promptManager.switchComposeTab(route.tabID, focusIntent: .preservesLiveText)
                }
            },
            navigate: { _ in
                guard await isBindingCurrent(),
                      targetWindow.promptManager.activeComposeTabID == tabID,
                      await targetWindow.agentModeViewModel.runtimeHost.w25ActiveSessionID(forTabID: tabID) == sessionID
                else { return }
                self.revealSpotlightTargetWindow(targetWindow, workspaceID: workspaceID, tabID: tabID)
                didReveal = true
            }
        )

        if didReveal { return .revealed }
        guard isSpotlightRequestCurrent(generation) else { return .cancelled }
        if await spotlightDeletionRegistry.isPermanentlyDeleted(sessionID: sessionID) {
            reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
            return .stale
        }
        if await spotlightDeletionRegistry.isDeletionInProgress(sessionID: sessionID) {
            return .blockedByDeletion
        }
        if !hasExactOpenSpotlightBinding(
            in: targetWindow, sceneID: sceneID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID
        ) {
            reconcileSpotlightStaleHitIfCurrent(itemID, generation: generation)
            return .stale
        }
        return .unavailable
    }

    private func eligibleSpotlightWindow(sceneID: UUID, workspaceID: UUID) -> WindowState? {
        guard !windowStatesManager.isTerminating else { return nil }
        let matches = windowStatesManager.sceneHosts.compactMap { host -> WindowState? in
            guard !host.isClosing,
                  let window = host.readyState,
                  !window.isClosing,
                  window.sceneID == sceneID,
                  window.nsWindow != nil,
                  !window.hasUnfinishedRestoreExecution,
                  windowStatesManager.allWindows.contains(where: { $0 === window }),
                  window.workspaceManager.isInitialized,
                  !window.workspaceManager.isSwitchingWorkspace,
                  window.workspaceManager.activeWorkspaceSwitch == nil,
                  window.workspaceManager.activeWorkspaceID == workspaceID,
                  window.workspaceManager.activeWorkspace?.id == workspaceID,
                  window.workspaceManager.isWorkspaceAvailableForWindowRestoration(workspaceID),
                  window.workspaceManager.domainWorkspaceHealthByID[workspaceID]?.acceptsMutations != false
            else { return nil }
            return window
        }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }

    private func hasExactOpenSpotlightBinding(
        in window: WindowState,
        sceneID: UUID,
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID
    ) -> Bool {
        guard eligibleSpotlightWindow(sceneID: sceneID, workspaceID: workspaceID) === window,
              let workspace = window.workspaceManager.activeWorkspace,
              !workspace.composeTabsDecodeWasLossy,
              workspace.composeTabs.contains(where: { $0.id == tabID && $0.activeAgentSessionID == sessionID }),
              !workspace.stashedTabs.contains(where: { $0.tab.id == tabID || $0.tab.activeAgentSessionID == sessionID }),
              let unique = window.workspaceManager.uniqueSessionCarrier(tabID: tabID),
              unique.workspaceID == workspaceID,
              unique.stashedTabID == nil,
              unique.tab.id == tabID,
              unique.tab.activeAgentSessionID == sessionID
        else { return false }
        let carriers = window.workspaceManager.sessionCarriers(sessionIDs: [sessionID])
        return carriers.count == 1
            && carriers[0].workspaceID == workspaceID
            && carriers[0].stashedTabID == nil
            && carriers[0].tab.id == tabID
            && carriers[0].tab.activeAgentSessionID == sessionID
    }

    private func isSpotlightHydrationCurrentSync(
        generation: UInt64,
        targetWindow: WindowState,
        originalWorkspace: WorkspaceModel,
        sceneID: UUID,
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID
    ) -> Bool {
        guard isSpotlightRequestCurrent(generation),
              eligibleSpotlightWindow(sceneID: sceneID, workspaceID: workspaceID) === targetWindow,
              let currentWorkspace = targetWindow.workspaceManager.activeWorkspace,
              AgentSessionRuntimeHost.w25SameWorkspaceStorage(originalWorkspace, currentWorkspace),
              hasExactOpenSpotlightBinding(
                  in: targetWindow,
                  sceneID: sceneID,
                  workspaceID: workspaceID,
                  tabID: tabID,
                  sessionID: sessionID
              )
        else { return false }
        let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        for window in liveWindows where window !== targetWindow {
            guard window.workspaceManager.activeWorkspaceID == workspaceID else { continue }
            guard let workspace = window.workspaceManager.activeWorkspace,
                  !workspace.composeTabsDecodeWasLossy,
                  window.workspaceManager.sessionCarriers(sessionIDs: [sessionID], tabIDs: [tabID]).isEmpty
            else { return false }
        }
        let targetScopeID = targetWindow.agentModeViewModel.runtimeSessionStore.id
        let directory = AgentSessionRuntimeStore.shared.directory
        return !directory.entries(forSessionID: sessionID).contains {
            $0.scopeID != targetScopeID || $0.workspaceID != workspaceID || $0.isConflicting
        }
    }

    private func isSpotlightHydrationCurrent(
        generation: UInt64,
        targetWindow: WindowState,
        originalWorkspace: WorkspaceModel,
        sceneID: UUID,
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID
    ) async -> Bool {
        guard isSpotlightRequestCurrent(generation),
              await !spotlightDeletionRegistry.isPermanentlyDeleted(sessionID: sessionID),
              await !spotlightDeletionRegistry.isDeletionInProgress(sessionID: sessionID),
              eligibleSpotlightWindow(sceneID: sceneID, workspaceID: workspaceID) === targetWindow,
              let currentWorkspace = targetWindow.workspaceManager.activeWorkspace,
              AgentSessionRuntimeHost.w25SameWorkspaceStorage(originalWorkspace, currentWorkspace),
              hasExactOpenSpotlightBinding(
                  in: targetWindow,
                  sceneID: sceneID,
                  workspaceID: workspaceID,
                  tabID: tabID,
                  sessionID: sessionID
              ),
              await !windowStatesManager.hasPreparedRuntime(sessionID)
        else { return false }
        if let prepared = targetWindow.agentModeViewModel.preparedSessionRuntimes,
           await prepared.hasPreparedRuntime(sessionID)
        {
            return false
        }

        // Check physical placement separately from writer readiness during hydration.
        let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        let physical = await AgentSessionCarrierResolver.judge(
            windows: liveWindows, sessionID: sessionID, workspaceID: workspaceID, includeRuntimeOwners: false
        )
        guard physical.agrees,
              !physical.census.replicatedSessionIDs.contains(sessionID),
              physical.census.rows.count == 1,
              physical.census.rows[0].window === targetWindow,
              physical.census.rows[0].tab.id == tabID,
              physical.census.rows[0].stashedTabID == nil
        else { return false }

        return await windowStatesManager.agentRuntimeStore.w25EvaluateSpotlightHydrationCurrent(
            sessionID: sessionID,
            workspaceID: workspaceID,
            tabID: tabID,
            targetScope: targetWindow.agentModeViewModel.runtimeSessionStore,
            otherScopes: liveWindows.filter { $0 !== targetWindow }.map(\.agentModeViewModel.runtimeSessionStore)
        )
    }

    private func revealSpotlightTargetWindow(
        _ target: WindowState,
        workspaceID: UUID,
        tabID: UUID?
    ) {
        let native = target.nsWindow
        let groupSelected = native?.tabGroup?.selectedWindow
        let minimized = (native?.isMiniaturized == true) || (groupSelected?.isMiniaturized == true)
        let background = MCPBackgroundModeCoordinator.shared
        let backgrounded = background.backgroundedWindowID == target.windowID

        if let spotlightRevealOverride {
            spotlightRevealOverride(
                target,
                SpotlightRevealContext(
                    windowID: target.windowID,
                    sceneID: target.sceneID,
                    workspaceID: workspaceID,
                    tabID: tabID,
                    minimized: minimized,
                    backgrounded: backgrounded
                )
            )
            return
        }

        Self.revealLoadedSession(
            minimized: minimized,
            backgrounded: backgrounded,
            deminiaturize: {
                if let groupSelected, groupSelected.isMiniaturized {
                    groupSelected.deminiaturize(nil)
                }
                if let native, native.isMiniaturized {
                    native.deminiaturize(nil)
                }
            },
            restore: background.restore,
            focus: {
                if let native, let group = native.tabGroup, group.selectedWindow !== native {
                    group.selectedWindow = native
                }
                target.focusWindowIfPossible()
            }
        )
    }
}
