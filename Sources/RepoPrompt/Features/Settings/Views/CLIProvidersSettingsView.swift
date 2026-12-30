import Accessibility
import AppKit
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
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
    @ObservedObject var codexSessionFence: CodexManagedSessionFence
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
        codexSessionFence = viewModel.codexSessionFence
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
    @State var browserLoginID: UUID?
    @State var copiedDeviceLoginID: UUID?
    var activeCodexManagedLoginFlow: CodexManagedLoginFlow? {
        guard viewModel.setupSignInTask != nil else { return nil }
        if viewModel.codexManagedLoginFlow == .deviceCode { return .deviceCode }
        return browserLoginID == viewModel.codexManagedLoginOperationID ? .browser : nil
    }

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
    @FocusState private var focusedCard: CLIProviderCard?
    @State private var editedCard: CLIProviderCard?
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
            viewModel.codexManagedLoginFlow == .deviceCode
                ? "Waiting for device-code sign-in to complete…"
                : "Waiting for ChatGPT login to complete…"
        case let .authRequired(message):
            message.isEmpty ? nil : message
        case let .failed(message):
            message.isEmpty ? nil : message
        case .idle, .executableUnavailable, .connected:
            nil
        }
    }

    private func revealCard(in proxy: ScrollViewProxy) {
        guard let card = CLIProviderCard.matching(revealProvider?.query) else { return }
        if card != .compatible {
            expandedCards.insert(card)
        }
        focusedCard = card == .compatible ? .backend(.glmZAI) : card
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
                .onAppear {
                    if activeCodexManagedLoginFlow == .deviceCode { expandedCards.insert(.codex) }
                }
                .onChange(of: viewModel.connectorSaveError) { _, error in
                    if let error {
                        AccessibilityNotification.Announcement(error).post()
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
        VStack(alignment: .leading) {
            Text("Agent CLIs").font(.title2.bold())
            Text(ProviderNotice.runs).fixedSize(horizontal: false, vertical: true)
            if editedCard == nil, let error = viewModel.connectorSaveError {
                Text(error).foregroundStyle(.red)
            }
            AgentPermissionSecureStorageDegradedBanner(diagnostics: providerPermissionsVM.diagnostics)
            codexCard
            Divider()
            claudeCodeCard
            Divider()
            claudeCompatibleBackendsSection.id(CLIProviderCard.compatible)
            Divider()
            openCodeCard
            Divider()
            cursorCard
            Divider()
            grokBuildCard
            Divider()
            antigravityCard
            Divider()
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

    func providerCard(
        _ card: CLIProviderCard,
        feature: OptionalFeature,
        title: String,
        status: @autoclosure () -> String,
        saved: Bool = false,
        notice: String? = nil,
        primary: ProviderAction? = nil,
        revokeEndpoint: (() -> Void)? = nil,
        infoURL: String?,
        @ViewBuilder detail: @escaping () -> some View
    ) -> some View {
        let controls = CLIProviderControls(
            enabled: Binding(
                get: { viewModel.isOn(feature) },
                set: { on in
                    editedCard = card
                    if on {
                        viewModel.turnOn(feature)
                    } else {
                        viewModel.turnOffCLI(feature)
                    }
                }
            ),
            saved: saved,
            setupNotice: card == .codex && primary != nil ? ProviderNotice.codex : nil,
            focus: ($focusedCard, card),
            error: editedCard == card ? viewModel.connectorSaveError : nil,
            revokeEndpoint: revokeEndpoint
        )
        return ProviderRow(
            title: title,
            status: controls.enabled.wrappedValue ? status() : "Off",
            notice: notice,
            primary: primary,
            infoURL: infoURL,
            cli: controls,
            expanded: Binding(
                get: { expandedCards.contains(card) },
                set: {
                    if $0 {
                        expandedCards.insert(card)
                    } else {
                        expandedCards.remove(card)
                    }
                }
            ),
            detail: detail
        )
        .id(card)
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
            .fixedSize(horizontal: false, vertical: true)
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

    var claudeCodeCard: some View {
        let missing = viewModel.claudeCodeCLIStatus.isKnownMissing
        let setup = "https://docs.claude.com/en/docs/claude-code/setup"
        return providerCard(
            .claude,
            feature: .claudeCode,
            title: "Claude Code",
            status: ProviderStatus.claude(
                viewModel.claudeCodeCLIStatus,
                verified: viewModel.showsClaudeCodeConnectedBadge && viewModel.isVerifiedContextBuilderProvider(.claudeCode),
                error: viewModel.claudeCodeError,
                testing: isLoadingClaudeCode
            ),
            saved: viewModel.isClaudeCodeConnected,
            primary: missing ? ProviderAction("Install Guide ↗") { openURL(setup) } : nil,
            infoURL: missing ? nil : setup
        ) {
            if case let .binaryMissing(message) = viewModel.claudeCodeCLIStatus {
                Text(message).foregroundStyle(.orange)
            }
            if let error = viewModel.claudeCodeError {
                Text(error).foregroundStyle(.red)
            }
            if !viewModel.isClaudeCodeConnected {
                Text("Run `claude login` in Terminal, then test the connection.")
            }
            Text(ProviderNotice.test).font(.callout)
            ProviderTestButton(provider: "Claude Code", isLoading: isLoadingClaudeCode, action: testClaudeCodeConnection)
            if viewModel.isClaudeCodeConnected {
                Button("Disconnect", action: signOutFromClaudeCode)
                directProviderPermissionsSummaryRow(for: .claude)
                claudeCodePromptSettingsDisclosure
            }
            SavedSubscriptionAccounts(store: viewModel.featureSettings, backend: .claudeCode)
        }
    }
}

enum ProviderStatus {
    static func claude(_ cli: ClaudeCodeCLIStatus, verified: Bool, error: String?, testing: Bool) -> String {
        if testing || cli == .probing {
            return "Checking…"
        }
        if cli.isKnownMissing {
            return "CLI not found"
        }
        if error != nil {
            return "Check failed"
        }
        if verified {
            return "Connected"
        }
        return cli.binaryPresent ? "Installed · Connection unverified" : "Not checked"
    }

    static func codex(_ phase: CodexConnectionPhase, verified: Bool) -> String {
        switch phase {
        case .executableUnavailable: "Runtime unavailable"
        case .failed: "Check failed"
        case .loggingIn: "Signing in…"
        case .authRequired: "Sign-in required"
        case .resolvingExecutable, .refreshingAuth, .testingAppServer: "Checking…"
        case .connected, .idle: verified ? "Connected" : "Not checked"
        }
    }
}
