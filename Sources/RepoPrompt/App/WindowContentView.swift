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

/// This view holds exactly one @StateObject WindowState, meaning
/// each new Window/Scene gets its own WindowState.
struct WindowContentView: View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject var versionManager: VersionManager
    /// Not observed: only the lifecycle callbacks below use it, and observing it re-evaluated every
    /// window root whenever any window opened or closed.
    private var windowStatesManager: WindowStatesManager {
        WindowStatesManager.shared
    }

    @EnvironmentObject var sparkleManager: SparkleUpdaterManager

    /// The WindowState itself (your big manager of fileManager, promptManager, etc.)
    @StateObject private var windowState: WindowState

    @Binding private var sceneID: UUID?

    init(sceneID: Binding<UUID?> = .constant(nil)) {
        _sceneID = sceneID
        let initial = sceneID.wrappedValue
        _windowState = StateObject(wrappedValue: WindowState(
            domainRuntime: AppDomainRuntimeComposition.shared.runtime,
            sceneSample: .init(initial: initial, stateInitial: sceneID.wrappedValue)
        ))
    }

    var body: some View {
        ZStack {
            if windowState.sceneReady {
                content
            } else if windowState.sceneBlocked {
                VStack {
                    Text("This window could not be matched to a saved workspace.")
                    Button("Use as New Window") { windowState.reconcileScene(adopt: true) }
                }
            } else {
                ProgressView("Restoring window…")
            }
        }
        // Let SwiftUI own the window title. Without this, the scene re-applies the
        // default app-name title over the workspace name whenever it refreshes the
        // window chrome (visible in both window titles and native tab names).
        .navigationTitle(windowState.displayedWindowTitle)
        .removingSystemToolbarTitle()
        .background {
            WindowAccessor(onMove: { window in
                if let window { windowState.observeSceneMove(window) }
            }) { window in
                windowState.attachWindow(window)
                if window != nil { windowState.receiveScene($sceneID, attached: true) }
            }
        }
        .onChange(of: sceneID) { _, _ in windowState.receiveScene($sceneID) }
        .onAppear {
            if let sample = windowState.sceneSample, !sample.appeared {
                sample.appeared = true
                sample.appearance = sceneID
            }
            StartupPhaseLog.mark(.windowAppeared, window: windowState.windowID)
            MCPExternalEventsMonitor.shared.scheduleCleanupOnce()
            GlobalKeyboardShortcutsCoordinator.shared.closeMenuShortcut.reconcile()

            GlobalKeyboardShortcutsCoordinator.shared.installUpdateAction { [sparkleManager] in
                if sparkleManager.availableUpdate != nil {
                    sparkleManager.performAvailableUpdateAction()
                } else if sparkleManager.canInitiateUpdateCheck {
                    sparkleManager.checkForUpdates()
                }
            }

            AppWindowOpener.shared.installSceneActions(openWindow)
        }
    }

    private var content: some View {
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

    static func close(_ windowState: WindowState) {
        let windowStatesManager = windowState.windowStatesManager ?? WindowStatesManager.shared
        SettingsWindowCoordinator.shared.closeIfTargeting(windowState)

        // Stop focus/title side-effects early to avoid SwiftUI observation crashes during teardown.
        windowState.beginClose()

        // Save the current workspace state before closing, but avoid extra teardown work
        // or publish-heavy persistence once app termination has begun.
        if !windowStatesManager.isTerminating, windowState.sceneSample == nil || windowState.sceneReady {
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
