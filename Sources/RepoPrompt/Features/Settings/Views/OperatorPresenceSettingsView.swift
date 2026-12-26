import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import SwiftUI

/// Operator Presence settings. Agent Mode Overview shows only a summary row that links here.
struct OperatorPresenceSettingsView: View {
    @ObservedObject private var settings = GlobalSettingsStore.shared
    @AppStorage(SettingKeys.agentModeOperatorPresenceAutoHereOnFocus) private(set) var autoHereOnFocus = false
    @AppStorage(OperatorPresencePreferences.scopeKey) private(set) var scope = OperatorPresencePreferences.Scope.overseersAndOptedIn
    @AppStorage(OperatorPresencePreferences.inactivityKey) private(set) var storedMinutes = OperatorPresencePreferences.defaultInactivityMinutes
    @AppStorage(OperatorPresencePreferences.announcesAwayKey) private(set) var announcesAway = false
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    var enabled: Bool {
        settings.optionalFeatures().isOn(.operatorPresence)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(16, max: 24)) {
                headerSection
                preferenceControls
                Divider()
                globalActionsSection
            }
            .padding(fontPreset.scaledClamped(20, max: 28))
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(4, max: 7)) {
            Text("Operator Presence")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 22, weight: .bold))
            Text("Tell participating agents whether you are Here or Away. Presence is information only. It never approves, answers or interrupts anything, and it resets when the app quits.")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var preferenceControls: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(10, max: 15)) {
            Toggle("Enable Operator Presence", isOn: Binding(
                get: { enabled }, set: { settings.setFeatures([.operatorPresence: $0]) }
            ))
            Group {
                Picker("Share my presence with", selection: $scope) {
                    Text("Overseers + opted-in chats").tag(OperatorPresencePreferences.Scope.overseersAndOptedIn)
                    Text("Opted-in chats only").tag(OperatorPresencePreferences.Scope.optedInOnly)
                }
                Picker("Set Away after inactivity", selection: Binding(
                    get: { OperatorPresencePreferences.normalizedMinutes(storedMinutes) }, set: { storedMinutes = $0 }
                )) {
                    ForEach(OperatorPresenceAnnouncement.inactivityMinutes, id: \.self) { Text("\($0) minutes").tag($0) }
                    Text("Never").tag(0)
                }
                Toggle("Auto-set presence to Here when opening/focusing a window", isOn: $autoHereOnFocus)
                SettingToggle(
                    title: "Wake idle agents when I go Away automatically",
                    description: "Sends one message to each idle sharing chat when inactivity sets it Away. Each message uses a turn. Pause all automatic wakes also pauses these messages.",
                    isOn: $announcesAway
                )
            }
            .disabled(!enabled)
        }
    }

    private var globalActionsSection: some View {
        SettingSection(
            title: "I'm Back and I'm Away",
            description: "I'm Back tells every sharing chat you are Here, wakes idle agents, and brings their windows forward. I'm Away marks sharing chats Away silently without waking agents. While Operator Presence is on, find both in its menu bar item, the Dock menu, the app menu, and the presence button in a chat's composer."
        ) {
            // Shows a shortcut only while it works. An assigned shortcut with the same keys replaces it.
            Text(OperatorPresenceShortcut.title("I'm Back", .here))
            Text(OperatorPresenceShortcut.title("I'm Away", .away))
        }
    }

    /// The live state shown on Agent Mode Overview.
    static func summary(enabled: Bool, storedMinutes: Int) -> String {
        guard enabled else { return "Off" }
        let minutes = OperatorPresencePreferences.normalizedMinutes(storedMinutes)
        return minutes == 0 ? "On · Never set Away for inactivity" : "On · Away after \(minutes) minutes of inactivity"
    }
}
