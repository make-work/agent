import SwiftUI

struct ProviderAction {
    let title: String
    let run: (() -> Void)?

    init(_ title: String, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        run = disabled ? nil : action
    }
}

struct ProviderRow<Detail: View>: View {
    let title: String
    let status: String
    var notice: String?
    var primary: ProviderAction?
    var disclosure = "Manage"
    var infoURL: String?
    @Binding var expanded: Bool
    @ViewBuilder var detail: () -> Detail

    var body: some View {
        VStack(alignment: .leading) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    identity.frame(idealWidth: 240, maxWidth: .infinity, alignment: .leading)
                    actions.fixedSize()
                }
                VStack(alignment: .leading) {
                    identity
                    ViewThatFits(in: .horizontal) {
                        actions.fixedSize()
                        VStack(alignment: .trailing) { buttons }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            if expanded {
                detail()
                if let infoURL, let url = URL(string: infoURL) {
                    Link("Provider website ↗", destination: url).accessibilityLabel("Open \(title) website")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text(status).foregroundStyle(.secondary)
            if let notice {
                Text(notice).font(.callout)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View {
        HStack { buttons }
    }

    @ViewBuilder private var buttons: some View {
        if let primary {
            Button { primary.run?() } label: {
                Text(primary.title).fontWeight(.medium).frame(minWidth: 166)
            }
            .buttonStyle(.bordered)
            .disabled(primary.run == nil)
            .accessibilityLabel("\(primary.title), \(title)")
        }
        Button(expanded ? "Hide" : disclosure) { expanded.toggle() }
            .buttonStyle(.borderless)
            .frame(minWidth: 72, alignment: .trailing)
            .accessibilityLabel("\(expanded ? "Hide" : disclosure), \(title)")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

struct ProviderSwitch: View {
    let title: String
    let notice: String
    var configured = false
    @Binding var enabled: Bool

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading) {
                Text(title).font(.headline)
                if configured {
                    Text("Configured").foregroundStyle(.secondary)
                }
                Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
    }
}

enum ProviderNotice {
    static let codex = "Separate from ~/.codex. ChatGPT may require identity verification."
    static let grok = "Grok Build gets your saved xAI key even after login. It chooses credentials for Agent Mode, Chat, Oracle, Context Builder and model discovery (including setup). xAI bills key use."
    static let zai = "Saving or deleting this key affects both the Z.ai API and its Claude Code backend."

    static func compatible(enabled: Bool) -> String {
        enabled
            ? "Disabling all three keeps keys and settings."
            : "Enabling restores all configured backends. Claude Code uses each provider’s key, not your Claude login. Z.ai shares its API key. Charges may apply."
    }

    static func otherAPI(enabled: Bool) -> String {
        enabled
            ? "Disabling all six keeps keys and settings."
            : "Restores all six: DeepSeek, Fireworks, Grok, Groq, Ollama and Z.ai. Z.ai shares its Claude Code backend key.\n\(grok)"
    }
}
