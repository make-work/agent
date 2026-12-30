import SwiftUI

struct ProviderAction {
    let title: String
    let run: (() -> Void)?

    init(_ title: String, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        run = disabled ? nil : action
    }
}

struct CLIProviderControls {
    let enabled: Binding<Bool>
    var saved = false
    var setupNotice: String?
    var focus: (binding: FocusState<CLIProviderCard?>.Binding, card: CLIProviderCard)?
    var error: String?
    var revokeEndpoint: (() -> Void)?
}

struct ProviderRow<Detail: View>: View {
    let title: String
    let status: String
    var notice: String?
    var primary: ProviderAction?
    var disclosure = "Manage"
    var infoURL: String?
    var cli: CLIProviderControls?
    @Binding var expanded: Bool
    @ViewBuilder var detail: () -> Detail

    var body: some View {
        VStack(alignment: .leading) {
            if let cli {
                HStack(alignment: .top) {
                    if let focus = cli.focus {
                        detailsButton.focused(focus.binding, equals: focus.card)
                    } else {
                        detailsButton
                    }
                    Toggle(title, isOn: cli.enabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("\(title) connector")
                }
                if let notice {
                    Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let error = cli.error {
                    Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            } else {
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
            }
            if expanded {
                if let cli, !cli.enabled.wrappedValue {
                    Text("Turn on to set up.")
                        .fixedSize(horizontal: false, vertical: true)
                    if let revoke = cli.revokeEndpoint {
                        Button("Revoke endpoint permission", role: .destructive, action: revoke)
                    }
                } else {
                    if let notice = cli?.setupNotice {
                        Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    if cli != nil, let primary {
                        Button(primary.title) { primary.run?() }
                            .disabled(primary.run == nil)
                            .accessibilityLabel("\(primary.title), \(title)")
                    }
                    detail()
                }
                if let infoURL, let url = URL(string: infoURL) {
                    Link("Provider website ↗", destination: url).accessibilityLabel("Open \(title) website")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    private var displayedStatus: String {
        guard let cli, !cli.enabled.wrappedValue else { return status }
        return cli.saved ? "Off · Configuration saved" : "Off"
    }

    private var detailsButton: some View {
        Button { expanded.toggle() } label: {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .frame(width: 12)
                identity.frame(maxWidth: .infinity, alignment: .leading)
            }
            .lineLimit(nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) details, \(displayedStatus)")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text(displayedStatus).foregroundStyle(.secondary)
            if cli == nil, let notice {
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
    static let runs = "Turning off blocks new runs. Current runs finish and chats are kept."
    static let compatible = "Z.ai, Kimi Code and Custom use the Claude Code CLI with their own API keys. Charges may apply."
    static let endpoint = "Only use a trusted endpoint. It receives your key and prompts. Requests may incur charges."
    static let test = "Testing sends a prompt and may use your plan or incur charges."
    static let codex = "Separate from ~/.codex. ChatGPT may require identity verification."
    static let grokCLI = "Grok Build may use your saved xAI key for runs, setup and model discovery, even after login. xAI bills key use."
    static let grok = "Grok Build gets your saved xAI key even after login. It chooses credentials for Agent Mode, Chat, Oracle, Context Builder and model discovery (including setup). xAI bills key use."
    static let zai = "Saving or deleting this key affects both the Z.ai API and its Claude Code backend."

    static func otherAPI(enabled: Bool) -> String {
        enabled
            ? "Disabling all six keeps keys and settings."
            : "Restores all six: DeepSeek, Fireworks, Grok, Groq, Ollama and Z.ai. Z.ai shares its Claude Code backend key.\n\(grok)"
    }
}
