import RepoPromptDesignSystem
import RepoPromptDomainRuntime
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
                    title: "Features and providers",
                    description: "Turning something off stops its work. Your chats, keys and choices are kept."
                ) {
                    ForEach(OptionalFeature.allCases, id: \.self) { feature in
                        SettingToggle(
                            title: feature.name,
                            description: feature.effectOfTurningOff,
                            isOn: Binding(
                                get: { settings.optionalFeatures().isOn(feature) },
                                set: { settings.setFeatures([feature: $0]) }
                            )
                        )
                    }
                }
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

private extension OptionalFeature {
    var effectOfTurningOff: String {
        switch self {
        case .mobileRemote: "When off, your phone and other devices cannot connect to this Mac."
        case .contextBuilder: "When off, Context Builder runs stop and agents lose the context_builder tool."
        case .spotlight: "When off, chats and workspaces no longer appear in Spotlight."
        case .operatorPresence: "When off, agents are no longer told whether you are here or away."
        case .history: "When off, agents cannot search or read past chats."
        case .branchSwitcher: "When off, the sidebar shows the current branch but cannot change it."
        case .openCode, .cursor, .devin, .grokBuild: "When off, its agents and models are unavailable."
        case .compatibleBackends: "When off, GLM, Kimi and custom Claude-compatible agents are unavailable."
        case .openRouter, .customEndpoint, .azure: "When off, its models are unavailable."
        case .otherHTTP: "When off, Ollama, DeepSeek, Fireworks, Grok, Groq and Z.AI models are unavailable."
        }
    }
}
