import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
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

    private var minutes: Int {
        OperatorPresencePreferences.normalizedMinutes(storedMinutes)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(16, max: 24)) {
                Toggle(isOn: Binding(get: { enabled }, set: { settings.setFeatures([.operatorPresence: $0]) })) {
                    Text("Operator Presence")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 22, weight: .bold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Group {
                    GroupBox("Share my presence with") {
                        Picker("Share my presence with", selection: $scope) {
                            Text("All agents \(Text("(excluding subagents)").foregroundColor(.secondary))")
                                .tag(OperatorPresencePreferences.Scope.allAgents)
                            Text("Only overseers and opted-in chats").tag(OperatorPresencePreferences.Scope.overseersAndOptedIn)
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }
                    GroupBox("Automatic status") {
                        VStack(spacing: 8) {
                            Picker(selection: Binding(get: { minutes }, set: { storedMinutes = $0 })) {
                                ForEach(OperatorPresenceAnnouncement.inactivityMinutes, id: \.self) { Text("\($0) minutes").tag($0) }
                                Text("Never").tag(0)
                            } label: {
                                Text("Set Away after inactivity").frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Divider()
                            Toggle(isOn: $autoHereOnFocus) {
                                Text("Set Here when I focus Agent").frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(6)
                    }
                    GroupBox("Announcements") {
                        Toggle(isOn: $announcesAway) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Wake idle agents when I go Away automatically")
                                if announcesAway, minutes != 0 {
                                    Text("Uses one turn per idle agent.").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .disabled(minutes == 0)
                        .padding(6)
                    }
                }
                .disabled(!enabled)
            }
            .toggleStyle(.switch)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 13))
            .padding(fontPreset.scaledClamped(20, max: 28))
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    /// The live state shown on Agent Mode Overview.
    static func summary(enabled: Bool, storedMinutes: Int) -> String {
        guard enabled else { return "Off" }
        let minutes = OperatorPresencePreferences.normalizedMinutes(storedMinutes)
        return minutes == 0 ? "On · Never set Away for inactivity" : "On · Away after \(minutes) minutes of inactivity"
    }
}
