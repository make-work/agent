//
//  WindowContentView.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-03-24.
//

import RepoPromptDesignSystem
import RepoPromptSettingsUI
import SwiftUI

struct MainWindowRoot: View {
    let content: WindowContentView
    let versionManager: VersionManager
    let sparkleManager: SparkleUpdaterManager
    @ObservedObject var fontScale: FontScaleManager

    var body: some View {
        content
            .environment(\.navigateToLoadedAgentSession) { sessionID in
                await AppDeepLinkRouter.shared.routeLoadedAgentSession(sessionID: sessionID)
            }
            .environmentObject(versionManager)
            .environmentObject(sparkleManager)
            .environmentObject(WindowStatesManager.shared)
            .environmentObject(fontScale)
            .toolbarRole(.automatic)
            .frame(minWidth: 948, idealWidth: 1080, minHeight: 600)
            .environment(\.font, fontScale.preset.font)
            .environment(\.repoPromptFontScalePreset, fontScale.preset)
    }
}

struct WindowContentView: View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject var sparkleManager: SparkleUpdaterManager

    @StateObject private var host: MainWindowSceneHost

    @Binding private var sceneID: UUID?

    init(sceneID: Binding<UUID?> = .constant(nil)) {
        _sceneID = sceneID
        let initial = sceneID.wrappedValue
        _host = StateObject(wrappedValue: Self.makeSceneHost(
            sceneSample: .init(initial: initial, stateInitial: sceneID.wrappedValue)
        ))
    }

    static func makeSceneHost(
        sceneSample: WindowRestoreCoordinator.SceneSample, windowStatesManager: WindowStatesManager? = nil,
        defersMinimizedAgentDetail: Bool = AppLaunchConfiguration.current.defersMinimizedAgentDetail
    ) -> MainWindowSceneHost {
        MainWindowSceneHost(
            sceneSample: sceneSample, windowStatesManager: windowStatesManager,
            defersMinimizedAgentDetail: defersMinimizedAgentDetail
        )
    }

    var body: some View {
        ZStack {
            if let state = host.presented {
                PresentedWindow(windowState: state)
                    .agentDetailPresentation(in: host)
            } else if host.sceneBlocked {
                VStack {
                    Text("This window could not be matched to a saved workspace.")
                    Button("Use as New Window") { host.reconcileScene(adopt: true) }
                }
            } else {
                if host.wakeDelayed {
                    Text("This workspace is taking longer than expected. You can minimize the window while it finishes.")
                } else {
                    ProgressView("Restoring window…")
                }
            }
        }
        // Let SwiftUI own the window title. Without this, the scene re-applies the
        // default app-name title over the workspace name whenever it refreshes the
        // window chrome (visible in both window titles and native tab names).
        .navigationTitle(host.title)
        .removingSystemToolbarTitle()
        .background {
            WindowAccessor(onMove: { window in
                if let window { host.observeSceneMove(window) }
            }) { window in
                host.attachWindow(window)
                if window != nil { host.receiveScene($sceneID, attached: true) }
            }
        }
        .onChange(of: sceneID) { _, _ in host.receiveScene($sceneID) }
        .onAppear {
            if let sample = host.sceneSample, !sample.appeared {
                sample.appeared = true
                sample.appearance = sceneID
            }
            StartupPhaseLog.mark(.windowAppeared, window: host.windowID)
            MCPExternalEventsMonitor.shared.scheduleCleanupOnce()
            GlobalKeyboardShortcutsCoordinator.shared.closeMenuShortcut.reconcile()

            GlobalKeyboardShortcutsCoordinator.shared.installUpdateAction { [sparkleManager] in
                if sparkleManager.availableUpdate != nil {
                    if sparkleManager.canInstallAvailableUpdate {
                        sparkleManager.installUpdate()
                    }
                } else if sparkleManager.canInitiateUpdateCheck {
                    sparkleManager.checkForUpdates()
                }
            }

            AppWindowOpener.shared.installSceneActions(openWindow)
        }
    }

    static func close(_ windowState: WindowState) {
        let windowStatesManager = windowState.windowStatesManager ?? WindowStatesManager.shared
        SettingsWindowCoordinator.shared.closeIfTargeting(windowState)

        // Stop focus/title side-effects early to avoid SwiftUI observation crashes during teardown.
        windowState.beginClose()

        // Save the current workspace state before closing, but avoid extra teardown work
        // or publish-heavy persistence once app termination has begun.
        if !windowStatesManager.isTerminating {
            windowState.workspaceManager.pollAndSaveState()
        }

        guard !windowStatesManager.isTerminating else {
            windowState.aiQueriesService.cancelQuery()
            windowState.mcpServer.stopServiceObservation()
            return
        }

        windowStatesManager.unregisterWindowState(windowState)
        Task { await windowState.tearDown() }
    }
}

extension View {
    @MainActor
    func agentDetailPresentation(in host: MainWindowSceneHost) -> some View {
        environment(\.isAgentDetailDeferred, host.isAgentDetailDeferred)
    }
}

private struct PresentedWindow: View {
    @ObservedObject var windowState: WindowState
    @EnvironmentObject var versionManager: VersionManager
    @EnvironmentObject var sparkleManager: SparkleUpdaterManager

    var body: some View {
        ContentView(windowState: windowState)
            .safeAreaInset(edge: .top) { GlobalSettingsPersistenceBlockBanner(allowsSessionDismissal: true) }
            .safeAreaInset(edge: .top) { WorkspaceRecoveryBackupBlockBanner(workspaceManager: windowState.workspaceManager) }
            .debugBuildWindowEdge()
            .environmentObject(windowState) // If your subviews need it
            .environment(\.windowIsPresentationVisible, windowState.isPresentationVisible)
            .environment(\.agentModePerfRecorder, windowState.agentModeViewModel.perfRecorder)
            .environmentObject(sparkleManager)
            .environmentObject(versionManager) // Pass versionManager to ContentView
            .sheet(isPresented: $versionManager.shouldShowWelcomeView) {
                WelcomeView(isPresented: $versionManager.shouldShowWelcomeView, versionManager: versionManager)
            }
            .sheet(isPresented: $versionManager.shouldShowVersionPopup) {
                VersionPopupView(isPresented: $versionManager.shouldShowVersionPopup)
            }
    }
}

private extension View {
    @ViewBuilder
    func removingSystemToolbarTitle() -> some View {
        if #available(macOS 15.0, *) {
            toolbar(removing: .title)
        } else {
            self
        }
    }
}
