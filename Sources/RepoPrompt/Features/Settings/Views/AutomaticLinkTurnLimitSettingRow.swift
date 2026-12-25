import RepoPromptDesignSystem
import RepoPromptSettingsCore
import SwiftUI

/// Validated integer editor for the optional per-pair automatic turn limit.
///
/// Rejects fractional, negative, non-numeric, or overflowing input inline without changing the
/// persisted preference, and commits once on Apply or Return.
struct AutomaticLinkTurnLimitSettingRow: View {
    @ObservedObject var globalSettings: GlobalSettingsStore
    let fontPreset: FontScalePreset

    @State private var draftText: String = ""
    @State private var validationMessage: String?
    @State private var isInitialized = false

    private var committedLimit: Int {
        globalSettings.automaticLinkTurnLimit()
    }

    private var statusSummary: String {
        committedLimit == 0
            ? "Unlimited"
            : "\(committedLimit) per pair"
    }

    private var hasUncommittedEdit: Bool {
        draftText.trimmingCharacters(in: .whitespacesAndNewlines) != String(committedLimit)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Automatic turns per linked pair")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .medium))

                Text(statusSummary)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                Spacer(minLength: 8)

                TextField("0", text: $draftText)
                    .textFieldStyle(.roundedBorder)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .monospacedDigit()
                    .frame(width: 84)
                    .onSubmit {
                        commitDraft()
                    }
                    .onChange(of: draftText) { _, _ in
                        if validationMessage != nil {
                            validationMessage = nil
                        }
                    }
                    .accessibilityLabel("Automatic turns per linked pair")
                    .accessibilityValue(statusSummary)

                Button("Apply") {
                    commitDraft()
                }
                .controlSize(.small)
                .disabled(!hasUncommittedEdit && validationMessage == nil)
            }

            if let validationMessage {
                Text(validationMessage)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(Self.helpText)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            syncDraftFromStore()
        }
        .onChange(of: globalSettings.automaticLinkTurnLimit()) { _, newValue in
            draftText = String(newValue)
            validationMessage = nil
        }
    }

    private func syncDraftFromStore() {
        guard !isInitialized else { return }
        draftText = String(committedLimit)
        validationMessage = nil
        isInitialized = true
    }

    private func commitDraft() {
        guard let parsed = GlobalSettingsStore.parseAutomaticLinkTurnLimitInput(draftText) else {
            validationMessage = Self.validationErrorText
            return
        }
        validationMessage = nil
        guard globalSettings.setAutomaticLinkTurnLimit(parsed) else {
            validationMessage = Self.validationErrorText
            return
        }
        draftText = String(parsed)
    }

    static let validationErrorText =
        "Enter 0 for unlimited or a positive whole number."

    static let helpText =
        "Caps automatic back-and-forth turns between linked agents (0 = unlimited)."
}
