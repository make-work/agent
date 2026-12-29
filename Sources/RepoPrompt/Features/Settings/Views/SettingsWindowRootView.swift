import RepoPromptDesignSystem
import RepoPromptSettingsUI
import SwiftUI

struct SettingsWindowRootView: View {
    @ObservedObject var model: SettingsWindowModel
    let windowState: WindowState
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
            selectedTab: $model.selectedTab,
            closeAction: nil
        )
        // Retargeting must also discard editors bound to the previous window.
        .id(ObjectIdentifier(windowState))
        .safeAreaInset(edge: .top) { GlobalSettingsPersistenceBlockBanner(allowsSessionDismissal: false) }
        .environmentObject(windowState)
        .environmentObject(windowState.workspaceManager)
        .environmentObject(SparkleUpdaterManager.shared)
        .environmentObject(FontScaleManager.shared)
        .environment(\.font, fontScale.preset.font)
        .environment(\.repoPromptFontScalePreset, fontScale.preset)
    }
}
