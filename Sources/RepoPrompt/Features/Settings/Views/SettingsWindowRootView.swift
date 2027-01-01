import RepoPromptDesignSystem
import RepoPromptSettingsUI
import SwiftUI

struct SettingsWindowRootView: View {
    @ObservedObject var model: SettingsWindowModel
    let windowState: WindowState
    var firstLaunch: AgentSetupView.FirstLaunch?
    @ObservedObject private var fontScale = FontScaleManager.shared
    @ObservedObject private var presentation = AgentOnboardingPresentationCoordinator.shared

    var body: some View {
        SettingsView(
            promptViewModel: windowState.promptManager,
            apiSettingsViewModel: windowState.apiSettingsViewModel,
            windowState: windowState,
            onAPIKeyUpdated: {
                Task {
                    await windowState.promptManager.refreshAvailableModels()
                }
            },
            selectedTab: Binding(get: { model.selectedTab }, set: model.select),
            // A finished wizard stays listed while it is on screen.
            showsWizard: model.offersWizard || model.selectedTab.destination == .setupWizard,
            firstLaunch: firstLaunch
        )
        // Retargeting must also discard editors bound to the previous window.
        .id(ObjectIdentifier(windowState))
        .safeAreaInset(edge: .top) {
            // The main window already owns its persistence banner.
            if firstLaunch == nil { GlobalSettingsPersistenceBlockBanner(allowsSessionDismissal: false) }
        }
        .environmentObject(windowState)
        .environmentObject(windowState.workspaceManager)
        .environmentObject(SparkleUpdaterManager.shared)
        .environmentObject(FontScaleManager.shared)
        .environment(\.font, fontScale.preset.font)
        .environment(\.repoPromptFontScalePreset, fontScale.preset)
    }
}
