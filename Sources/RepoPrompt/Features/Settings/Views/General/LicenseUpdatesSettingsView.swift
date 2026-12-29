import RepoPromptSettingsUI
import SwiftUI

struct LicenseUpdatesSettingsView: View {
    @ObservedObject private var sparkleManager: SparkleUpdaterManager

    var closeAction: (() -> Void)?

    init(closeAction: (() -> Void)? = nil) {
        _sparkleManager = ObservedObject(wrappedValue: SparkleUpdaterManager.shared)
        self.closeAction = closeAction
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SettingSection(
                    title: "Software Updates",
                    description: "Manage application updates"
                ) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 8) {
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
                        }

                        Toggle(
                            "Automatically check for updates",
                            isOn: Binding(
                                get: { sparkleManager.automaticallyChecksForUpdates },
                                set: { sparkleManager.automaticallyChecksForUpdates = $0 }
                            )
                        )
                        .disabled(!sparkleManager.sparkleConfigurationValid)

                        Toggle(isOn: $sparkleManager.includeAlphaReleases) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Include alpha releases")
                                Text("Alpha builds may be less stable. Turning this off won’t downgrade the app.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(!sparkleManager.canChangeUpdateChannel)
                    }
                }

                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}
