import AppKit
import Combine
import RepoPromptFileSystem
import RepoPromptShared

//
//  WorkspaceEntryRootView.swift
//  RepoPrompt
//

import SwiftUI

/// Full-window entry view. Routes between full-screen onboarding and workspace chooser.
struct WorkspaceEntryRootView: View {
    @ObservedObject var workspaceManager: WorkspaceManagerViewModel
    @ObservedObject var host: ContentViewModel
    @ObservedObject private var presentation = AgentOnboardingPresentationCoordinator.shared
    private var windowID: Int {
        host.state.windowID
    }

    init(host: ContentViewModel) {
        workspaceManager = host.workspaceManager
        self.host = host
    }

    var body: some View {
        Group {
            switch host.workspaceEntryTab {
            case .setupGuide:
                setupGuideContent
            case .workspaces:
                workspaceChooserContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Full-Screen Onboarding

    var setupSettings: SettingsWindowRootView? {
        guard let setup = presentation.setup, setup.windowID == windowID else { return nil }
        return SettingsWindowRootView(model: setup.model, windowState: host.state) { target in
            try await host.finishAgentSetup(target, from: setup.model)
        }
    }

    @ViewBuilder
    private var setupGuideContent: some View {
        #if MINIBRAIN_AGENT
            setupSettings.disabled(presentation.isFinishing)
        #else
            if let vm = host.onboardingViewModel {
                AgentOnboardingWizardView(viewModel: vm, windowID: windowID, onContinueToMain: host.continueFromOnboarding)
            }
        #endif
    }

    // MARK: - Workspace Chooser

    private var workspaceChooserContent: some View {
        WorkspaceLandingView(
            workspaceManager: workspaceManager,
            onOpenWorkspace: { ws in
                Task {
                    _ = await workspaceManager.openWorkspaceFromLibrary(ws)
                }
            },
            onManageWorkspaces: {
                NotificationCenter.default.post(
                    name: .showManageWorkspacesTab,
                    object: nil,
                    userInfo: ["windowID": windowID]
                )
            },
            onSelectFolder: {
                Task { await openFolder() }
            },
            maxRecent: 10,
            maxWidth: 900,
            topPadding: 0,
            horizontalPadding: 32,
            layoutStyle: .expanded,
            greetingText: "Welcome to \(MCPFilesystemIdentity.current.menuDisplayName)",
            onSetupGuide: AgentOnboardingGate.usesAgentSetup && presentation.progress != .notStarted ? nil : {
                if AgentOnboardingGate.usesAgentSetup {
                    host.presentAgentSetup(manual: true)
                    return
                }
                host.ensureOnboardingViewModel()
                host.onboardingViewModel?.resetToStart()
                host.workspaceEntryTab = .setupGuide
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .background {
            if MinibrainProfileBootstrap.isChooserDue {
                WindowPresentationObserver { MinibrainProfileBootstrap.acknowledgeChooser() }
            } else if AgentOnboardingGate.usesAgentSetup, presentation.setupWindowID == nil, !presentation.isFinishing, AgentOnboardingGate.shouldShow() {
                WindowPresentationObserver(onPresented: retrySetup)
                    .onReceive(host.state.$isPresentationVisible.removeDuplicates()) { if $0 { retrySetup() } }
                    .onReceive(host.state.commandQueueDidDrain) { retrySetup() }
                    .onReceive(host.windowStatesManager.restoreCoordinator.snapshotDidLoad) { retrySetup() }
                    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { note in
                        guard let window = note.object as? NSWindow else { return }
                        if window === host.state.nsWindow || window === SettingsWindowCoordinator.shared.standaloneWizard { retrySetup() }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .workspaceSwitchOverlayDidChange, object: workspaceManager)) { _ in retrySetup() }
            }
        }
    }

    private func retrySetup() {
        // Leave AppKit attachment before changing the SwiftUI route. Recheck visibility and ownership then.
        Task { @MainActor [weak host] in host?.presentAgentSetup(manual: false) }
    }

    @MainActor
    private func openFolder() async {
        do {
            try await workspaceManager.pickFolderAndOpenWorkspace(
                title: "Open Folder",
                message: "Choose a folder to open. If it matches an existing workspace root, that workspace will reopen.",
                behavior: .createNewWorkspace
            )
        } catch {
            // User cancelled or error
        }
    }
}
