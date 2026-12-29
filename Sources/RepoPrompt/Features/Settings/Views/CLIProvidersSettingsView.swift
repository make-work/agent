import AppKit
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptProcess
import RepoPromptSettingsUI
import SwiftUI

enum CLIProviderCard: Hashable {
    case codex, claude, compatible, backend(ClaudeCodeCompatibleBackendID)
    case openCode, cursor, grokBuild, antigravity, devin

    static func matching(_ query: String?) -> Self? {
        guard let query else { return nil }
        let key = query.lowercased().filter { $0.isLetter || $0.isNumber }
        func matches(_ aliases: String...) -> Bool {
            aliases.contains { key.contains($0) }
        }
        if matches("kimi", "moonshot") {
            return .backend(.kimi)
        }
        if matches("glm", "zai") {
            return .backend(.glmZAI)
        }
        if matches("codex", "chatgpt", "contextwindow", "customexecutable", "runtime", "devicecode", "quota", "allowance", "subscription") {
            return .codex
        }
        if key == "custom" || matches("cccustom", "customclaude", "customcompatible", "custombackend", "compatiblecustom") {
            return .backend(.custom)
        }
        if matches("compatible") {
            return .compatible
        }
        if matches("claude", "anthropic", "syspromptpackaging") {
            return .claude
        }
        if matches("opencode") {
            return .openCode
        }
        if matches("cursor") {
            return .cursor
        }
        if matches("grok", "xai") {
            return .grokBuild
        }
        if matches("antigravity", "google") || key == "agy" {
            return .antigravity
        }
        if matches("devin") {
            return .devin
        }
        return nil
    }
}

struct CLIProvidersSettingsView: View {
    func compatibleHTTPConsentView(for id: ClaudeCodeCompatibleBackendID) -> some View {
        ProviderHTTPConsentView(
            endpoint: viewModel.compatibleBackendConfig(for: id).baseURL,
            consentEndpoint: Binding(
                get: { viewModel.compatibleBackendConfig(for: id).httpCredentialConsentEndpoint },
                set: { endpoint in
                    var updated = viewModel.compatibleBackendConfig(for: id)
                    updated.httpCredentialConsentEndpoint = endpoint
                    viewModel.saveCompatibleBackendConfig(updated)
                }
            )
        )
    }

    @ObservedObject var viewModel: APISettingsViewModel
    @ObservedObject var promptViewModel: PromptViewModel
    @ObservedObject var codexSessionFence = CodexManagedSessionFence.shared
    let windowID: Int
    let codexRuntimeActiveSelection: CodexRuntimePreferences.Selection
    var onAPIKeyUpdated: (() -> Void)?
    /// Optional navigation callback so provider cards can deep-link into Agent Permissions
    /// (or any other settings tab). When absent the link row is hidden.
    ///
    /// SEARCH-HELPER: Open Agent Permissions, Configure in Agent Permissions, A4 progressive disclosure
    var onNavigate: ((SettingsTab) -> Void)?
    let revealProvider: ProviderReveal?

    @StateObject var providerPermissionsVM: AgentProviderPermissionsSettingsViewModel

    init(
        viewModel: APISettingsViewModel,
        promptViewModel: PromptViewModel,
        windowID: Int,
        providerPermissionsViewModel: @MainActor @escaping () -> AgentProviderPermissionsSettingsViewModel,
        onAPIKeyUpdated: (() -> Void)? = nil,
        onNavigate: ((SettingsTab) -> Void)? = nil,
        revealProvider: ProviderReveal? = nil
    ) {
        self.viewModel = viewModel
        self.promptViewModel = promptViewModel
        self.windowID = windowID
        codexRuntimeActiveSelection = CodexRuntimePreferences.activeSelection
        self.onAPIKeyUpdated = onAPIKeyUpdated
        self.onNavigate = onNavigate
        self.revealProvider = revealProvider
        _providerPermissionsVM = StateObject(wrappedValue: providerPermissionsViewModel())
    }

    @State var showAlert = false
    @State var alertMessage = ""
    @State var isLoadingClaudeCode = false
    @State var isLoadingCodex = false
    @State var isSigningOutCodex = false
    @State var activeCodexManagedLoginFlow: CodexManagedLoginFlow?
    @State var codexManagedLoginOperationID: UUID?
    @State var codexManagedDeviceCode: CodexManagedChatgptDeviceCode?
    @State var didCopyCodexManagedDeviceCode = false
    @State var showCodexSignOutConfirmation = false
    @State var isLoadingOpenCode = false
    @State var isLoadingCursor = false
    @State var isLoadingGrokBuild = false
    @State var isLoadingDevin = false
    @State var isLoadingAntigravity = false
    @State var isLoadingZAI = false
    @State var showClaudeCodeTraceDump = false
    @State var showCodexTraceDump = false
    @State var showOpenCodeTraceDump = false
    @State var showCursorTraceDump = false
    @State var showGrokBuildTraceDump = false
    @State var isClaudePromptSettingsExpanded = false
    @State var claudeNativePromptMode = ClaudeAgentToolPreferences.agentModePromptDelivery()

    // Progressive disclosure state stays user-controlled. Async provider refreshes must not
    // expand or collapse cards after the user starts interacting with this view.
    @State private var expandedCards: Set<CLIProviderCard> = []
    @State var confirmsCodexMCPImport = false
    @State var isImportingCodexMCP = false
    @State var codexMCPImportStatus: String?
    @State var codexMCPPendingImport: String?
    @State var isCodexRuntimeAdvancedExpanded: Bool = false
    @AppStorage(CodexContextWindowPreferences.key) var codexContextWindowSelectionRaw: String?
    @State var codexRuntimePendingSelection = CodexRuntimePreferences.selection()
    @State var codexRuntimePreflight: CodexProviderHelpers.CodexRuntimeSettingsPreflight?
    @State var isLoadingCodexRuntimePreflight = false
    @State var detectedCodexExecutables: [CLIExecutableDiscovery.DetectedExecutable]?
    @State var isDetectingCodexExecutables = false

    // Per-backend secret text entry buffers (GLM uses viewModel.zaiApiKey directly).
    // SEARCH-HELPER: Claude-Compatible Backends settings, Kimi API key entry, Custom backend key entry
    @State var kimiSecretInput: String = ""
    @State var customSecretInput: String = ""
    @State var isSavingKimiSecret: Bool = false
    @State var isSavingCustomSecret: Bool = false
    @State var testingCompatibleBackends: [ClaudeCodeCompatibleBackendID: Task<Void, Never>] = [:]

    // Per-backend "Advanced" disclosure state.
    @State var isGLMAdvancedExpanded: Bool = false
    @State var isKimiAdvancedExpanded: Bool = false

    var codexStatusText: String? {
        switch viewModel.codexConnectionPhase {
        case .resolvingExecutable:
            "Verifying the managed Codex runtime…"
        case .refreshingAuth:
            "Checking Codex authentication…"
        case .testingAppServer:
            "Testing Codex app-server…"
        case .loggingIn:
            codexManagedDeviceCode == nil
                ? "Waiting for ChatGPT login to complete…"
                : "Waiting for device-code sign-in to complete…"
        case .authRequired:
            "Sign in with ChatGPT to use Codex."
        case let .failed(message):
            message.isEmpty ? nil : message
        case .idle, .executableUnavailable, .connected:
            nil
        }
    }

    private func revealCard(in proxy: ScrollViewProxy) {
        guard let card = CLIProviderCard.matching(revealProvider?.query) else { return }
        // Hidden backend cards only become scroll targets after an explicit opt-in.
        if case .backend = card, !viewModel.isOn(.compatibleBackends) {
            proxy.scrollTo(CLIProviderCard.compatible, anchor: .top)
            return
        }
        if card != .compatible {
            expandedCards.insert(card)
        }
        let query = revealProvider?.query.lowercased() ?? ""
        if card == .codex, query.contains("executable") {
            isCodexRuntimeAdvancedExpanded = true
        }
        if card == .claude, query.contains("prompt") {
            isClaudePromptSettingsExpanded = true
        }
        proxy.scrollTo(card, anchor: .top)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { providerCards }
                .onChange(of: revealProvider, initial: true) { revealCard(in: proxy) }
                .onChange(of: viewModel.isOn(.compatibleBackends)) {
                    if case .backend? = CLIProviderCard.matching(revealProvider?.query) {
                        revealCard(in: proxy)
                    }
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            // The initial settings load already resumes discovery after Setup.
            guard await viewModel.refreshDirectCLIProviderConnectionState(), !AgentOnboardingGate.isSetupPending else { return }
            viewModel.refreshDevinModels()
            viewModel.refreshSettingsCLIStatus()
        }
    }

    private var providerCards: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Agent CLIs")
                    .font(.title2)
                    .fontWeight(.semibold)
                Text("Choose a command-line agent to set up. Installing a CLI doesn’t sign you in.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 4)

            AgentPermissionSecureStorageDegradedBanner(diagnostics: providerPermissionsVM.diagnostics)
            codexCard
            claudeCodeCard
            SubscriptionAccountsReadOnlySection()
            claudeCompatibleBackendsSection.id(CLIProviderCard.compatible)
            openCodeCard
            cursorCard
            grokBuildCard
            antigravityCard
            devinCard
        }
        .padding(16)
        .alert(isPresented: $showAlert) {
            if showCodexSignOutConfirmation {
                Alert(
                    title: Text(CodexManagedSignOutConfirmation.title),
                    message: Text(CodexManagedSignOutConfirmation.message),
                    primaryButton: .destructive(
                        Text(CodexManagedSignOutConfirmation.confirmTitle),
                        action: stopCodexSessionsAndSignOut
                    ),
                    secondaryButton: .cancel(Text(CodexManagedSignOutConfirmation.cancelTitle))
                )
            } else if showClaudeCodeTraceDump, viewModel.hasClaudeCodeTrace() {
                Alert(
                    title: Text("Agent CLIs"),
                    message: Text(alertMessage),
                    primaryButton: .default(Text("Save Trace to Downloads"), action: dumpClaudeTrace),
                    secondaryButton: .cancel(Text("OK"), action: { showClaudeCodeTraceDump = false })
                )
            } else if showCodexTraceDump, viewModel.hasCodexTrace() {
                Alert(
                    title: Text("Agent CLIs"),
                    message: Text(alertMessage),
                    primaryButton: .default(Text("Save Trace to Downloads"), action: dumpCodexTrace),
                    secondaryButton: .cancel(Text("OK"), action: { showCodexTraceDump = false })
                )
            } else if showOpenCodeTraceDump, viewModel.hasOpenCodeTrace() {
                Alert(
                    title: Text("Agent CLIs"),
                    message: Text(alertMessage),
                    primaryButton: .default(Text("Save Trace to Downloads"), action: dumpOpenCodeTrace),
                    secondaryButton: .cancel(Text("OK"), action: { showOpenCodeTraceDump = false })
                )
            } else if showCursorTraceDump, viewModel.hasCursorTrace() {
                Alert(
                    title: Text("Agent CLIs"),
                    message: Text(alertMessage),
                    primaryButton: .default(Text("Save Trace to Downloads"), action: dumpCursorTrace),
                    secondaryButton: .cancel(Text("OK"), action: { showCursorTraceDump = false })
                )
            } else {
                Alert(
                    title: Text("Agent CLIs"),
                    message: Text(alertMessage),
                    dismissButton: .default(Text("OK"))
                )
            }
        }
        .onChange(of: showAlert) { newValue in
            if !newValue {
                showClaudeCodeTraceDump = false
                showCodexTraceDump = false
                showOpenCodeTraceDump = false
                showCursorTraceDump = false
                showCodexSignOutConfirmation = false
            }
        }
    }

    func openURL(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    var claudeCodeCLIUnavailableDetail: String {
        if case let .binaryMissing(message) = viewModel.claudeCodeCLIStatus {
            return "\(message) This backend uses the `claude` command as its launcher, but not your Claude account."
        }
        return "Claude CLI isn't installed. Install Claude Code first — this backend uses the `claude` command as its launcher, but not your Claude account."
    }

    // MARK: - Provider Card Shell

    func providerCard(
        title: String,
        subtitle: String,
        infoURL: String,
        isConnected: Bool,
        connectedLabel: String = "Connected",
        disconnectedLabel: String = "Not Connected",
        card: CLIProviderCard,
        @ViewBuilder expandedContent: () -> some View
    ) -> some View {
        let expanded = expandedCards.contains(card)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if expanded {
                            expandedCards.remove(card)
                        } else {
                            expandedCards.insert(card)
                        }
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                        Text(title).font(.headline)
                        Spacer()
                        connectionBadge(
                            isConnected: isConnected,
                            connectedLabel: connectedLabel,
                            disconnectedLabel: disconnectedLabel
                        )
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue("\(isConnected ? connectedLabel : disconnectedLabel), \(expanded ? "expanded" : "collapsed")")
                .accessibilityHint(expanded ? "Collapse provider settings" : "Expand provider settings")

                Button(action: { openURL(infoURL) }) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("More information about \(title)")
            }
            .padding(.horizontal, 12)

            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    Divider()
                        .padding(.horizontal, 12)

                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 12)

                    expandedContent()
                        .padding(.horizontal, 12)
                }
                .padding(.bottom, 12)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(NSColor.separatorColor).opacity(0.5), lineWidth: 0.5)
        )
        .id(card)
    }

    func connectionBadge(
        isConnected: Bool,
        connectedLabel: String = "Connected",
        disconnectedLabel: String = "Not Connected"
    ) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(isConnected ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(isConnected ? connectedLabel : disconnectedLabel)
                .font(.caption)
                .foregroundColor(isConnected ? .green : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule()
                .fill(isConnected ? Color.green.opacity(0.1) : Color.secondary.opacity(0.08))
        )
    }

    // MARK: - Direct-Provider Permissions Summary

    func directProviderPermissionsSummaryRow(for providerID: AgentProviderBindingID) -> some View {
        let summary = providerPermissionsVM.directPermissionSummary(for: providerID)
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: "lock.shield")
                .font(.system(size: 11))
                .foregroundColor(summary.isWarning ? .orange : .secondary)
            HStack(spacing: 4) {
                Text("\(summary.label):")
                    .foregroundColor(.secondary)
                Text(summary.levelTitle)
                    .foregroundColor(summary.isWarning ? .orange : .primary)
                    .fontWeight(summary.isWarning ? .medium : .regular)
            }
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.tail)
            Spacer(minLength: 8)
            if let onNavigate {
                Button {
                    AgentPermissionsScopeRouter.shared.requestScope(.directAgents)
                    onNavigate(.agentPermissions)
                } label: {
                    Label("Open Permissions", systemImage: "arrow.up.forward.app")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    // MARK: - Claude Code Card

    private var claudeSetupStatus: String {
        if viewModel.claudeCodeCLIStatus.isKnownMissing {
            return "CLI not found"
        }
        if viewModel.claudeCodeError != nil {
            return "Check failed"
        }
        return viewModel.isClaudeCodeBinaryPresent ? "Installed · Not connected" : "Not connected"
    }

    var claudeCodeCard: some View {
        providerCard(
            title: "Claude Code CLI",
            subtitle: "Use your Claude Code sign-in for Anthropic models. Compatible backends use their own keys.",
            infoURL: "https://docs.claude.com/en/docs/claude-code/setup",
            isConnected: viewModel.showsClaudeCodeConnectedBadge,
            disconnectedLabel: claudeSetupStatus,
            card: .claude
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if viewModel.isClaudeCodeConnected {
                    // Actions
                    HStack(spacing: 8) {
                        ProviderTestButton(provider: "Claude Code", isLoading: isLoadingClaudeCode, action: testClaudeCodeConnection)
                            .buttonStyle(CustomButtonStyle())

                        Spacer()

                        Button(action: { signOutFromClaudeCode() }) {
                            Text("Disconnect")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(CustomButtonStyle())
                    }

                    directProviderPermissionsSummaryRow(for: .claude)

                    Text("Routing GLM models through claude? See CC Zai below.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Advanced prompt settings — tucked away
                    claudeCodePromptSettingsDisclosure
                } else {
                    HStack(spacing: 10) {
                        if viewModel.claudeCodeCLIStatus.isKnownMissing {
                            Button("Set Up…") { openURL("https://docs.claude.com/en/docs/claude-code/setup") }
                                .accessibilityLabel("Open Claude Code setup instructions")
                        }
                        Text(
                            viewModel.claudeCodeCLIStatus.isKnownMissing
                                ? "Install Claude Code or add it to PATH, then sign in and test."
                                : "Sign in with `claude login` in Terminal, then test the connection."
                        )
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        ProviderTestButton(provider: "Claude Code", isLoading: isLoadingClaudeCode, action: testClaudeCodeConnection)
                            .buttonStyle(CustomButtonStyle())
                    }
                }

                if let error = viewModel.claudeCodeError {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(error)
                            .foregroundColor(.red)
                        Text("Compatible backends below use their own API keys when `claude` is installed.")
                            .foregroundColor(.secondary)
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
