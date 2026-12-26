import RepoPromptDesignSystem
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import SwiftUI

/// Dedicated settings page for automatic agent wakes (Keep-alive, Auto-wake, linked turn limits,
/// and Claude pre-wake compaction). Agent Mode Overview shows only a compact summary link here.
struct AutomaticWakesSettingsView: View {
    @ObservedObject private var globalSettings = GlobalSettingsStore.shared
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(16, max: 24)) {
                headerSection
                masterSwitchSection
                Divider()
                limitsAndAgentControlSection
                Divider()
                compactionSection
            }
            .padding(fontPreset.scaledClamped(20, max: 28))
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(4, max: 7)) {
            Text("Automatic Wakes")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 22, weight: .bold))
            Text("Manage Keep-alive, Auto-wake, and linked turn limits across all chats.")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var masterSwitchSection: some View {
        toggleRow(
            title: "Pause all automatic wakes",
            description: "Pauses Keep-alive and Auto-wake across all chats. Your own messages still work.",
            isOn: Binding(
                get: { globalSettings.automaticWakesPaused() },
                set: { globalSettings.setAutomaticWakesPaused($0) }
            )
        )
    }

    private var limitsAndAgentControlSection: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(14, max: 20)) {
            AutomaticLinkTurnLimitSettingRow(
                globalSettings: globalSettings,
                fontPreset: fontPreset
            )

            toggleRow(
                title: "Allow agents to adjust their own wake settings",
                description: "Lets agents tune their own Keep-alive and Auto-wake schedule.",
                isOn: Binding(
                    get: { globalSettings.allowsSelfWakeConfiguration() },
                    set: {
                        globalSettings.setAllowsSelfWakeConfiguration($0)
                        ServerNetworkManager.catalogAdvertisementDidChange()
                        Task { await ServerNetworkManager.shared.broadcastToolListChanged() }
                    }
                )
            )
        }
    }

    private var compactionSection: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
            Picker("Compact Claude context before Auto-wake", selection: Binding(
                get: { globalSettings.claudeWakeCompactionThresholdPercent() },
                set: { globalSettings.setClaudeWakeCompactionThresholdPercent($0) }
            )) {
                Text("Off").tag(0)
                ForEach(Array(70 ... 90), id: \.self) { percent in
                    Text("\(percent)%").tag(percent)
                }
            }
            .pickerStyle(.menu)

            Text("Claude Code only. Compacts context before an automatic wake when usage reaches this threshold.")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func toggleRow(
        title: String,
        description: String,
        isOn: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(3, max: 6)) {
            Toggle(title, isOn: isOn)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .medium))
            Text(description)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, fontPreset.scaledClamped(20, max: 28))
        }
    }

    /// Compact summary shown on Agent Mode Overview.
    static func summary(paused: Bool, turnLimit: Int) -> String {
        if paused {
            return "Paused"
        }
        let normalizedLimit = GlobalSettingsStore.normalizedAutomaticLinkTurnLimit(turnLimit)
        return normalizedLimit == 0
            ? "Active · Unlimited turns per pair"
            : "Active · \(normalizedLimit) \(normalizedLimit == 1 ? "turn" : "turns") per pair"
    }
}
