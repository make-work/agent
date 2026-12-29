import RepoPromptDesignSystem
import RepoPromptSettingsUI
import SwiftUI

struct SettingsWindowRootView: View {
    @ObservedObject var model: SettingsWindowModel
    let windowState: WindowState
    var firstLaunch: AgentSetupView.FirstLaunch? = nil
    @ObservedObject private var fontScale = FontScaleManager.shared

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
