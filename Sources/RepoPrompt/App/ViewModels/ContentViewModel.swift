import AppKit
import Combine
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import SwiftUI

// MARK: - App Root Route

/// Top-level routing: workspace entry flow vs main app content.
enum AppRootRoute: Equatable {
    /// Full-window workspace chooser + optional setup guide.
    case workspaceEntry
    /// Normal app content.
    case main
}

/// Tabs within the workspace entry flow.
enum WorkspaceEntryTab: Equatable {
    case workspaces
    case setupGuide
}

// MARK: - ContentViewModel

@MainActor
class ContentViewModel: ObservableObject {
    // App-level routing
    @Published var rootRoute: AppRootRoute = .main
    @Published var workspaceEntryTab: WorkspaceEntryTab = .workspaces
    @Published var onboardingViewModel: AgentOnboardingWizardViewModel?
    private var setupActivationID: UUID?

    /// Using Combine for notification handling
    private var cancellables = Set<AnyCancellable>()

    #if DEBUG
        private var workspaceRouteConsumptionHandlerForTesting: ((UUID?) -> Void)?

        func setWorkspaceRouteConsumptionHandlerForTesting(_ handler: ((UUID?) -> Void)?) {
            precondition(
                workspaceRouteConsumptionHandlerForTesting == nil || handler == nil,
                "Workspace route consumption supports only one test recorder"
            )
            workspaceRouteConsumptionHandlerForTesting = handler
        }
    #endif

    /// Instead of storing each manager individually, store a reference to the whole window's state.
    let state: WindowState

    /// Shortcut properties
    var promptManager: PromptViewModel {
        state.promptManager
    }

    var apiSettingsViewModel: APISettingsViewModel {
        state.apiSettingsViewModel
    }

    var workspaceManager: WorkspaceManagerViewModel {
        state.workspaceManager
    }

    let windowStatesManager: WindowStatesManager

    var isMCPApprovalPresentedHere: Bool {
        windowStatesManager.mcpApprovalHostWindowID == state.windowID
            && !state.isClosing
            && state.mcpServer.pendingClientID != nil
            && state.mcpServer.pendingApprovalGeneration != nil
            && state.mcpServer.isApprovalOverlayVisible
    }

    init(state: WindowState) {
        self.state = state
        windowStatesManager = state.windowStatesManager ?? .shared

        // Sync workspace changes to drive routing. The consumer deliberately rereads current
        // manager state after scheduling rather than trusting the emitted ID.
        state.workspaceManager.$activeWorkspaceID
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let readID = synchronizeRouteWithCapturedSelection()
                #if DEBUG
                    workspaceRouteConsumptionHandlerForTesting?(readID)
                #else
                    _ = readID
                #endif
            }
            .store(in: &cancellables)

        // The root shell reads approval state through this model. Forward only
        // presentation changes so a request can appear without unrelated root
        // navigation, without invalidating the root for every MCP dashboard update.
        state.mcpServer.$pendingClientID
            .combineLatest(
                state.mcpServer.$pendingApprovalGeneration,
                state.mcpServer.$pendingApprovalExecutablePath,
                state.mcpServer.$isApprovalOverlayVisible
            )
            .removeDuplicates { $0 == $1 }
            .combineLatest(windowStatesManager.$mcpApprovalHostWindowID.map { $0 == state.windowID }.removeDuplicates())
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    // MARK: - Route Management

    /// Whether this window has no active workspace loaded (empty/chooser state).
    var isInSystemFallback: Bool {
        capturedSelectionRouteState().isEmptyWindow
    }

    /// Reads the active ID exactly once and resolves that same ID, so one evaluation cannot
    /// mix two different selections.
    private func capturedSelectionRouteState() -> (activeID: UUID?, isEmptyWindow: Bool) {
        let activeID = state.workspaceManager.activeWorkspaceID
        let hasActiveWorkspace = state.workspaceManager.workspace(withID: activeID) != nil
        return (activeID, !hasActiveWorkspace)
    }

    /// Called on first appear to determine initial route and optionally show onboarding.
    func evaluateInitialRouteIfNeeded() {
        if AppLaunchConfiguration.current.forcedRootRoute == .main {
            rootRoute = .main
            return
        }
        if isInSystemFallback {
            rootRoute = .workspaceEntry

            // Agent claims only after the chooser host is actually visible. Reappearing must not reset it.
            if AgentOnboardingGate.usesAgentSetup { return }
            let shouldShow = AgentOnboardingGate.shouldShow()
            if shouldShow, AgentOnboardingPresentationCoordinator.shared.claimPresentationSlot() {
                ensureOnboardingViewModel()
                workspaceEntryTab = .setupGuide
            } else {
                workspaceEntryTab = .workspaces
            }
        } else {
            rootRoute = .main
        }
    }

    /// Shared route body; returns the active ID it actually evaluated.
    @discardableResult
    private func synchronizeRouteWithCapturedSelection() -> UUID? {
        let selection = capturedSelectionRouteState()
        if AppLaunchConfiguration.current.forcedRootRoute == .main {
            rootRoute = .main
            return selection.activeID
        }
        if selection.isEmptyWindow {
            if rootRoute != .workspaceEntry {
                rootRoute = .workspaceEntry
                workspaceEntryTab = .workspaces
            }
        } else {
            if rootRoute == .workspaceEntry {
                rootRoute = .main
                if AgentOnboardingGate.usesAgentSetup {
                    workspaceEntryTab = .workspaces
                }
            }
        }
        // Let the real composer mount, but retain the setup claim until its handoff settles.
        if !selection.isEmptyWindow, selection.activeID != setupActivationID {
            AgentOnboardingPresentationCoordinator.shared.releaseSetup(windowID: state.windowID)
        }
        return selection.activeID
    }

    /// A chooser may be composed before its window is visible or while a restore/link is taking ownership.
    func presentAgentSetup(manual: Bool) {
        guard AgentOnboardingGate.usesAgentSetup, rootRoute == .workspaceEntry, workspaceEntryTab == .workspaces,
              let window = state.nsWindow, state.kind == .standard, !state.isClosing, !windowStatesManager.isTerminating else { return }
        let coordinator = AgentOnboardingPresentationCoordinator.shared
        if manual, coordinator.routeSettings(.setupWizard) { return }
        let settings = SettingsWindowCoordinator.shared
        let routing = state.hasUnfinishedRestoreExecution || workspaceManager.isSwitchingWorkspace || state.isProcessingCommandQueue
            || !windowStatesManager.pendingURLs.isEmpty || windowStatesManager.isLoadingWindowRestoreSnapshot
            || (!manual && (state.restoreLifetime.hasAcceptedRestore || state.supersededStartupRestore))
        guard coordinator.claimSetup(
            windowID: state.windowID, pending: AgentOnboardingGate.shouldShow(),
            visible: WindowPresentationVisibility.sample(window), empty: workspaceManager.activeWorkspaceID == nil,
            intent: state.openIntent, busy: routing || state.wantsMCPStatusSheet || window.attachedSheet != nil || settings.standaloneWizard?.attachedSheet != nil,
            chooserDue: MinibrainProfileBootstrap.isChooserDue, manual: manual,
            focus: { [weak state] in state?.focusWindowIfPossible() }
        ) else { return }
        settings.closeStandaloneWizard()
        workspaceEntryTab = .setupGuide
    }

    var isCurrentSetupWindow: Bool {
        guard let window = state.nsWindow, !state.isClosing, state.windowStatesManager?.isTerminating == false else { return false }
        return AgentOnboardingPresentationCoordinator.shared.setupWindowID == state.windowID
            && (window.isKeyWindow || NSApp.keyWindow?.sheetParent === window)
    }

    func pickSetupFolder() async -> URL? {
        guard let window = state.nsWindow else { return nil }
        return await OpenPanelService.shared.pickFolder(
            title: "Open Folder", message: "Choose a project or an empty folder. A matching workspace will reopen.", attachedTo: window
        )
    }

    func revealSetupComposer(in destination: WindowState, tabID: UUID) -> Bool {
        guard let window = destination.nsWindow, window.attachedSheet == nil else { return false }
        if !window.isKeyWindow { destination.focusWindowIfPossible() }
        guard window.isKeyWindow, !destination.isClosing, destination.promptManager.activeComposeTabID == tabID else { return false }
        destination.promptManager.requestUserComposerActivation(tabID: tabID)
        return true
    }

    /// Only an explicit Set up later bypasses handoff. A cancelled picker never reaches acknowledgment.
    func finishAgentSetup(_ target: AgentSetupTarget?, from model: SettingsWindowModel) async throws {
        let coordinator = AgentOnboardingPresentationCoordinator.shared
        guard !Task.isCancelled, isCurrentSetupWindow, coordinator.setup?.model === model,
              model.selectedTab.destination == .setupWizard, !coordinator.isFinishing,
              rootRoute == .workspaceEntry, workspaceEntryTab == .setupGuide, workspaceManager.activeWorkspaceID == nil else { return }
        defer {
            setupActivationID = nil
            if workspaceManager.activeWorkspaceID != nil {
                coordinator.releaseSetup(windowID: state.windowID)
            } else if coordinator.setupWindowID == state.windowID, !state.isClosing {
                workspaceEntryTab = .setupGuide
            }
        }
        do {
            let completed = try await coordinator.finish(windowID: state.windowID) {
                if let target {
                    guard try await openSetupFolder(target, willActivate: { setupActivationID = $0 }) != nil,
                          coordinator.setupWindowID == state.windowID, !state.isClosing else { return false }
                } else {
                    state.apiSettingsViewModel.setupSignInTask?.cancel()
                }
                return try await AgentOnboardingGate.finishSetup()
            }
            guard completed, !state.isClosing else { return }
            coordinator.releaseSetup(windowID: state.windowID)
            continueFromOnboarding()
        } catch {
            // Never roll back a real workspace activation or hide it behind Setup. If the page
            // has gone, deliver the recoverable failure to that workspace instead.
            if let setupActivationID, workspaceManager.activeWorkspaceID == setupActivationID, !state.isClosing {
                workspaceManager.setPendingWorkspaceSwitchBlockedNotice(.init(title: "Setup didn’t finish", message: error.localizedDescription))
            } else {
                throw error
            }
        }
    }

    /// Waits its turn behind this model's first route update, which would otherwise close the guide again.
    func showSetupGuideIfWanted() {
        guard state.wantsSetupGuide else { return }
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.state.wantsSetupGuide else { return }
                self.state.wantsSetupGuide = false
                self.presentSetupGuide()
            }
        }
    }

    /// Shows the workspace entry flow with the setup guide tab.
    private func presentSetupGuide() {
        if AgentOnboardingGate.usesAgentSetup {
            SettingsWindowCoordinator.shared.open(windowState: state, selectedTab: .setupWizard)
            return
        }
        ensureOnboardingViewModel()
        onboardingViewModel?.resetToStart()
        workspaceEntryTab = .setupGuide
        rootRoute = .workspaceEntry
    }

    /// Dismiss workspace entry if the user explicitly invoked it (not forced by system fallback).
    func dismissWorkspaceEntryIfAllowed() {
        if AppLaunchConfiguration.current.forcedRootRoute == .main {
            rootRoute = .main
            return
        }
        if !isInSystemFallback {
            rootRoute = .main
        }
    }

    /// Completes onboarding from either first launch or the manually opened setup guide.
    ///
    /// First launch starts in the system fallback workspace, so there is no main workspace
    /// to continue into yet. In that case, leave the setup guide and show the workspace
    /// chooser. If a real workspace is already active, return to the main app.
    func continueFromOnboarding() {
        if AppLaunchConfiguration.current.forcedRootRoute == .main {
            rootRoute = .main
            return
        }
        if isInSystemFallback {
            rootRoute = .workspaceEntry
            workspaceEntryTab = .workspaces
        } else {
            rootRoute = .main
        }
    }

    /// Lazily creates the onboarding view model if needed.
    func ensureOnboardingViewModel() {
        guard onboardingViewModel == nil else { return }
        onboardingViewModel = AgentOnboardingWizardViewModel(apiSettingsViewModel: apiSettingsViewModel)
    }
}
