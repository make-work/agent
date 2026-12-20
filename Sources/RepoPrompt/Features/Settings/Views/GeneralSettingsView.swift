import AppKit
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import SwiftUI

struct GeneralSettingsView: View {
    // MARK: - Appearance Options

    @AppStorage("instructionsFontSize") private var instructionsFontSize: Double = 13
    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    @ObservedObject private var globalSettings = GlobalSettingsStore.shared

    // MARK: - Instructions Editor Settings

    @ObservedObject var promptViewModel: PromptViewModel

    // MARK: - View Models

    @ObservedObject var fileManager: WorkspaceFilesViewModel

    @ObservedObject private var sparkleManager = SparkleUpdaterManager.shared

    private var appearanceMode: AppearanceMode.RawValue {
        globalSettings.appearanceModeRaw()
    }

    private var appearanceModeBinding: Binding<AppearanceMode.RawValue> {
        Binding(
            get: { globalSettings.appearanceModeRaw() },
            set: { newValue in
                globalSettings.setAppearanceModeRaw(newValue)
                AppearanceController.shared.apply(modeRawValue: newValue)
            }
        )
    }

    private var collapseLatestFileChangesBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.collapseLatestFileChanges() },
            set: { globalSettings.setCollapseLatestFileChanges($0) }
        )
    }

    private var showTooltipsBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.showTooltips() },
            set: { globalSettings.setShowTooltips($0) }
        )
    }

    /// Close action for dismissing the settings view
    var closeAction: (() -> Void)?

    init(
        fileManager: WorkspaceFilesViewModel,
        promptViewModel: PromptViewModel,
        closeAction: (() -> Void)? = nil
    ) {
        self.fileManager = fileManager
        self.promptViewModel = promptViewModel
        self.closeAction = closeAction
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Software Updates Section
                SettingSection(
                    title: "Software Updates",
                    description: "Manage application updates"
                ) {
                    VStack(alignment: .leading, spacing: 16) {
                        // Status row
                        HStack(spacing: 8) {
                            // Status icon and text
                            Image(
                                systemName: sparkleManager.updateAvailable
                                    ? "arrow.down.circle.fill"
                                    : sparkleManager.appcastCheckState == .succeeded
                                    ? "checkmark.circle.fill"
                                    : "arrow.triangle.2.circlepath.circle"
                            )
                            .foregroundColor(
                                sparkleManager.updateAvailable
                                    ? .blue
                                    : sparkleManager.appcastCheckState == .succeeded ? .green : .secondary
                            )

                            Text(sparkleManager.updateStatusText)
                                .foregroundColor(sparkleManager.updateAvailable ? .blue : .secondary)

                            Spacer()

                            // Check for updates button
                            Button(sparkleManager.appcastCheckState == .checking ? "Checking…" : "Check for Updates") {
                                sparkleManager.checkForUpdates()
                                closeAction?()
                            }
                            .buttonStyle(.bordered)
                            .disabled(!sparkleManager.canInitiateUpdateCheck)
                        }

                        if let message = sparkleManager.updatesDisabledMessage {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }

                        if let availableUpdate = sparkleManager.availableUpdate {
                            Button(availableUpdate.installButtonTitle) {
                                sparkleManager.installUpdate()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!sparkleManager.canInstallAvailableUpdate)
                            .accessibilityLabel(availableUpdate.accessibilityLabel)
                            .accessibilityHint(availableUpdate.accessibilityHint)
                            .padding(.top, 2)
                        }

                        // Auto-update toggle (separate row for clarity)
                        Toggle(
                            "Automatically check for updates",
                            isOn: Binding(
                                get: { sparkleManager.automaticallyChecksForUpdates },
                                set: { sparkleManager.automaticallyChecksForUpdates = $0 }
                            )
                        )
                        .disabled(!sparkleManager.sparkleConfigurationValid)
                        .padding(.top, 4)
                    }
                }

                Divider()

                // Theme Section
                SettingSection(
                    title: "Theme",
                    description: "Choose your preferred color scheme"
                ) {
                    Picker("", selection: appearanceModeBinding) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(SegmentedPickerStyle())
                    .labelsHidden()
                    .frame(width: 300, alignment: .leading)
                }

                Divider()

                // Text Size Section
                SettingSection(
                    title: "Text Size",
                    description: "Controls the app's global text size"
                ) {
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("", selection: Binding(
                            get: { fontPreset.rawValue },
                            set: { FontScaleManager.shared.setRawValue($0) }
                        )) {
                            ForEach(FontScalePreset.allCases) { preset in
                                Text(preset.displayName).tag(preset.rawValue)
                            }
                        }
                        .pickerStyle(SegmentedPickerStyle())
                        .labelsHidden()
                        .frame(width: 300, alignment: .leading)

                        Text("Changes apply immediately.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Divider()

                // Display Options Section
                SettingSection(
                    title: "Display Options",
                    description: "Configure visual behavior"
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingToggle(
                            title: "Always Collapse File Changes",
                            description: "Reduces performance strain on very large generations.",
                            isOn: collapseLatestFileChangesBinding
                        )

                        SettingToggle(
                            title: "Show Tooltips",
                            description: "Enable tooltips when hovering over elements.",
                            isOn: showTooltipsBinding
                        )
                    }
                }

                Divider()

                // Instructions Editor Settings
                SettingSection(
                    title: "Instructions Editor Options",
                    description: "Customize behavior and appearance for the instructions text editor."
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingToggle(
                            title: "Enable Spell Checking in Instructions",
                            description: "Check for spelling mistakes in the instructions text area",
                            isOn: $promptViewModel.spellCheckInstructions
                        )

                        /*
                         HStack {
                         	Text("Instructions Font Size:")
                         	Slider(value: Binding(
                         		get: { instructionsFontSize },
                         		set: { instructionsFontSize = $0 }
                         	), in: 10...24, step: 1)
                         	Text("\(Int(instructionsFontSize)) pt")
                         		.frame(width: 40, alignment: .trailing)
                         }
                         */
                    }
                }

                Divider()

                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

/// Function to copy text to clipboard
private func copyToClipboard(_ text: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
}
