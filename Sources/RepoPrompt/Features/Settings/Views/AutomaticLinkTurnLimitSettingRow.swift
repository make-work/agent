import RepoPromptDesignSystem
import RepoPromptSettingsCore
import SwiftUI

struct AutomaticLinkTurnLimitSettingRow: View {
    @ObservedObject var globalSettings: GlobalSettingsStore
    let fontPreset: FontScalePreset
    @State private var editor = Editor()

    /// Only an unfinished custom edit is local. Moving to Custom never changes a live pair budget.
    struct Editor {
        enum Choice: Hashable {
            case unlimited, preset(Int), custom
        }

        static let presets = [5, 10, 20, 50]
        var draft: String?
        var invalid = false

        func selection(for limit: Int) -> Choice {
            if draft != nil {
                return .custom
            }
            if limit == 0 {
                return .unlimited
            }
            return Self.presets.contains(limit) ? .preset(limit) : .custom
        }

        mutating func select(_ choice: Choice, current: Int) -> Int? {
            self = Editor()
            switch choice {
            case .unlimited: return 0
            case let .preset(value): return value
            case .custom:
                draft = current == 0 ? "" : String(current)
                return nil
            }
        }

        @MainActor mutating func submit() -> Int? {
            guard let draft, let value = GlobalSettingsStore.parseAutomaticLinkTurnLimitInput(draft) else {
                invalid = true
                return nil
            }
            self = Editor()
            return value
        }
    }

    var body: some View {
        let limit = globalSettings.automaticLinkTurnLimit()
        let selection = editor.selection(for: limit)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Automatic turns per linked pair")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .medium))
                Spacer(minLength: 8)
                Picker("Automatic turns per linked pair", selection: Binding(
                    get: { selection },
                    set: { choice in
                        if let value = editor.select(choice, current: limit) {
                            globalSettings.setAutomaticLinkTurnLimit(value)
                        }
                    }
                )) {
                    Text("Unlimited").tag(Editor.Choice.unlimited)
                    ForEach(Editor.presets, id: \.self) { Text(String($0)).tag(Editor.Choice.preset($0)) }
                    Text("Custom").tag(Editor.Choice.custom)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 120)
            }
            if selection == .custom {
                HStack {
                    Text(limit == 0 ? "Current: Unlimited" : "Current: \(limit)")
                        .foregroundStyle(.secondary)
                    TextField("Turns", text: Binding(
                        get: { editor.draft ?? String(limit) },
                        set: { value in
                            editor.draft = value
                            editor.invalid = false
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    .frame(width: 100)
                    .onSubmit { commitDraft() }
                    .accessibilityLabel("Custom turns per pair")
                    Button("Apply") { commitDraft() }
                        .disabled(editor.draft == nil)
                }
                if editor.invalid {
                    Text("Enter 0 for unlimited or a positive whole number.")
                        .foregroundStyle(.red)
                }
            }
            Text(Self.helpText)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: limit) { _, _ in editor = Editor() }
    }

    private func commitDraft() {
        guard editor.draft != nil, let value = editor.submit() else { return }
        globalSettings.setAutomaticLinkTurnLimit(value)
    }

    static let helpText = "Both directions share one limit per pair. With a limit of 10, six automatic turns in one direction leave four in the other."
}
