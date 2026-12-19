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
            ? "0 — Unlimited"
            : "\(committedLimit) automatic \(committedLimit == 1 ? "turn" : "turns") per pair"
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

                TextField("0 — Unlimited", text: $draftText)
                    .textFieldStyle(.roundedBorder)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .monospacedDigit()
                    .frame(width: 112)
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
        "Enter 0 for unlimited or a whole positive number. Negative, fractional, or out-of-range values are not saved."

    static let helpText =
        "0 — Unlimited leaves automatic exchanges uncapped; two active sessions that keep producing new events can continue exchanging turns and incurring provider usage. When set to a positive number, both directions of a linked pair share that budget (including managed tasks), and linked starts or inputs that continue work count toward it. Raising or lowering the limit updates remaining capacity live without resetting retained usage; turning it off removes holds, turning it back on compares against retained usage, and activity while off is not backfilled."
}
