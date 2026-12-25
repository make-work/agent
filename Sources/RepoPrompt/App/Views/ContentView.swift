import SwiftUI

// MARK: - ContentView

struct ContentView: View {
    @StateObject private var viewModel: ContentViewModel
    @StateObject private var workspaceApprovalManager = WorkspaceApprovalManager.shared

    @State private var showWorkspaceSetup = false

    /// Sheet for naming a brand-new preset
    @State private var showCreatePresetSheet = false

    @State private var showMCPStatusSheet = false
    @State private var showWorkspaceSwitchOverlay = false

    /// Initialize with a single WindowState,
    /// then build a ContentViewModel from it.
    init(windowState: WindowState) {
        _viewModel = StateObject(wrappedValue: ContentViewModel(state: windowState))
    }

    var body: some View {
        ContentRootShellView(
            viewModel: viewModel,
            workspaceApprovalManager: workspaceApprovalManager,
            showWorkspaceSwitchOverlay: $showWorkspaceSwitchOverlay
        )
        .toolbar {
            ContentViewToolbarContent(windowState: viewModel.state)
        }
        .onAppear {
            showWorkspaceSwitchOverlay = viewModel.workspaceManager.isWorkspaceSwitchOverlayVisible

            // Evaluate initial route (workspace entry vs main) and auto-onboarding
            viewModel.evaluateInitialRouteIfNeeded()
            viewModel.showSetupGuideIfWanted()
            showMCPStatusIfWanted()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: .workspaceSwitchOverlayDidChange,
                object: viewModel.workspaceManager
            )
        ) { notification in
            if let isVisible = notification.userInfo?["isVisible"] as? Bool {
                showWorkspaceSwitchOverlay = isVisible
            }
        }
        .workspaceSwitchConfirmation(manager: viewModel.workspaceManager)
        .modifier(ContentViewSheetPresenter(
            viewModel: viewModel,
            showWorkspaceSetup: $showWorkspaceSetup,
            showCreatePresetSheet: $showCreatePresetSheet,
            showMCPStatusSheet: $showMCPStatusSheet
        ))
        .modifier(ContentViewNotificationHandler(
            windowState: viewModel.state,
            onShowWizard: { viewModel.showSetupGuideIfWanted() },
            onShowCreatePresetSheet: { showCreatePresetSheet = true },
            onShowMCPStatusSheet: { showMCPStatusIfWanted() },
            onAppWillRestartForUpdate: { closeAllSheets() }
        ))
        // Close all sheets when a connection approval request comes in
        .onChange(of: viewModel.isMCPApprovalPresentedHere, initial: true) { _, isVisible in
            if isVisible {
                closeAllSheets()
            }
        }
        // Close all sheets when a workspace approval request comes in for this window
        .onChange(of: isWorkspaceApprovalPresentedHere) { _, isPresented in
            if isPresented {
                closeAllSheets()
            }
        }
        .environmentObject(viewModel.workspaceManager)
    }

    /// Mirrors the shell's presentation scope so an approval targeted at another
    /// window does not dismiss this window's sheets.
    private var isWorkspaceApprovalPresentedHere: Bool {
        workspaceApprovalManager.isApprovalOverlayVisible
            && workspaceApprovalManager.pendingRequest != nil
            && WorkspaceApprovalPresentationPolicy.shouldPresent(
                targetWindowID: workspaceApprovalManager.presentedTargetWindowID,
                inWindowID: viewModel.state.windowID
            )
    }

    private func showMCPStatusIfWanted() {
        guard viewModel.state.wantsMCPStatusSheet else { return }
        viewModel.state.wantsMCPStatusSheet = false
        if !viewModel.isMCPApprovalPresentedHere {
            showMCPStatusSheet = true
        }
    }

    private func closeAllSheets() {
        withAnimation {
            showWorkspaceSetup = false
            showCreatePresetSheet = false
            showMCPStatusSheet = false
        }
    }
}
