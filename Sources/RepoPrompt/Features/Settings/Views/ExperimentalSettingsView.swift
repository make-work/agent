import RepoPromptDesignSystem
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import SwiftUI

struct ExperimentalSettingsView: View {
    @ObservedObject private var settings = GlobalSettingsStore.shared
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                SettingSection(
                    title: "Toolbar buttons",
                    description: "Show optional buttons in the composer and context controls. Hiding a button does not turn off its feature. Active composer controls stay available."
                ) {
                    toolbarToggle("Interview", button: .interview)
                    toolbarToggle("Re-prompt", button: .reprompt)
                    toolbarToggle("Model Router", button: .modelRouter)
                    toolbarToggle("Auto Effort", button: .autoEffort)
                    SettingToggle(
                        title: "Code Maps",
                        description: "Show Code Map entry points without changing scanning, prompt inclusion, or tools.",
                        isOn: visibilityBinding(.codeMaps)
                    )
                    toolbarToggle("Codex Computer Use", button: .computerUse)
                }
            }
            .padding(fontPreset.scaledClamped(20, max: 28))
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private func toolbarToggle(_ title: String, button: OptionalToolbarButton) -> some View {
        Toggle(title, isOn: visibilityBinding(button))
            .font(fontPreset.swiftUIFont(sizeAtNormal: 13))
    }

    private func visibilityBinding(_ button: OptionalToolbarButton) -> Binding<Bool> {
        Binding(
            get: { settings.shownOptionalToolbarButtons.contains(button) },
            set: { settings.setOptionalToolbarButton(button, shown: $0) }
        )
    }
}
