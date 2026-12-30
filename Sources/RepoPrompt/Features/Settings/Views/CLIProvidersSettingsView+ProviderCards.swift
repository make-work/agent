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
import RepoPromptShared
import SwiftUI

extension CLIProvidersSettingsView {
    // MARK: - Codex Card

    func codexAccountSummary(_ account: CodexManagedAccount) -> some View {
        let projection = account.settingsProjection
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
            GridRow {
                Text("Account")
                    .foregroundColor(.secondary)
                Text(projection.account)
                    .foregroundColor(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                Text("Plan")
                    .foregroundColor(.secondary)
                Text(projection.plan)
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                Text("Authentication")
                    .foregroundColor(.secondary)
                Text(projection.authentication)
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    var codexRuntimeSelectionControl: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "shippingbox.fill")
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Included with RepoPrompt")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Text("Codex \(CodexRuntimeAuthority.bundledVersion.description)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                if isLoadingCodexRuntimePreflight {
                    ProgressView()
                        .controlSize(.small)
                } else if codexRuntimePreflight?.bundledResolution.status == .available {
                    Label("Ready", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.green)
                } else if codexRuntimePreflight != nil {
                    Label("Unavailable", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            if !isLoadingCodexRuntimePreflight,
               let bundledResolution = codexRuntimePreflight?.bundledResolution,
               bundledResolution.status != .available
            {
                Text(bundledResolution.userMessage)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !isLoadingCodexRuntimePreflight, let preflight = codexRuntimePreflight {
                VStack(alignment: .leading, spacing: 4) {
                    Label(
                        "Active now: \(codexRuntimeChoiceDescription(codexRuntimeActiveSelection, resolution: preflight.activeResolution))",
                        systemImage: "play.circle.fill"
                    )
                    .font(.caption)
                    .foregroundColor(.secondary)

                    if codexRuntimeProjection.changesAfterRelaunch {
                        Label(
                            "After relaunch: \(codexRuntimeChoiceDescription(codexRuntimePendingSelection, resolution: preflight.pendingResolution))",
                            systemImage: "arrow.forward.circle.fill"
                        )
                        .font(.caption)
                        .foregroundColor(.orange)
                    }
                }

                if codexRuntimeSelectionIsCustom(codexRuntimeActiveSelection),
                   preflight.activeResolution.status != .available
                {
                    Text("Active runtime: \(preflight.activeResolution.userMessage)")
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if codexRuntimeProjection.changesAfterRelaunch,
                   preflight.pendingResolution.status != .available
                {
                    Text("After relaunch: \(preflight.pendingResolution.userMessage)")
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if codexRuntimePreflight?.ignoredLegacyEnvironmentOverride == true {
                Text("RepoPrompt ignored the legacy \(CodexRuntimeAuthority.externalExecutableOverrideEnvironmentKey) override. Choose a custom executable under Advanced if you still need it.")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isCodexRuntimeAdvancedExpanded.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(isCodexRuntimeAdvancedExpanded ? 90 : 0))
                    Text("Advanced")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())

            if isCodexRuntimeAdvancedExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text("RepoPrompt doesn’t verify or manage custom executables. They may be incompatible with the Codex app-server. Relaunch to switch runtimes and refresh models. Saved model selections stay unchanged.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if codexRuntimeProjection.changesAfterRelaunch,
                       let activePath = codexRuntimeExecutablePath(codexRuntimeActiveSelection)
                    {
                        Text("Active path: \(activePath)")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .hoverTooltip(activePath)
                    }

                    if let pendingPath = codexRuntimeExecutablePath(codexRuntimePendingSelection) {
                        Text("\(codexRuntimeProjection.changesAfterRelaunch ? "After relaunch path" : "Selected path"): \(pendingPath)")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .hoverTooltip(pendingPath)
                    }

                    if codexCustomRuntimeIsConfigured,
                       let resolution = codexRuntimePreflight?.pendingResolution,
                       resolution.status == .available,
                       let description = resolution.displayDescription
                    {
                        Text(
                            codexRuntimeProjection.changesAfterRelaunch
                                ? "After relaunch selection: \(description)"
                                : "Selected: \(description)"
                        )
                        .font(.caption)
                        .foregroundColor(.secondary)
                    }

                    HStack(spacing: 8) {
                        Menu {
                            Button {
                                setCodexRuntimeSelection(.bundled)
                            } label: {
                                let title = "Included Codex \(CodexRuntimeAuthority.bundledVersion)"
                                if CodexRuntimePreferences.areSemanticallyEquivalent(codexRuntimePendingSelection, .bundled) {
                                    Label(title, systemImage: "checkmark")
                                } else {
                                    Text(title)
                                }
                            }

                            if isDetectingCodexExecutables, detectedCodexExecutables == nil {
                                Text("Detecting Codex executables…")
                            }

                            ForEach(detectedCodexExecutables ?? [], id: \.path) { detected in
                                Button {
                                    setCodexRuntimeSelection(.external(path: detected.path))
                                } label: {
                                    let title = CodexExecutableDetection.menuItemTitle(for: detected.path)
                                    if CodexExecutableDetection.isSelected(
                                        externalPath: codexRuntimeExecutablePath(codexRuntimePendingSelection),
                                        detected: detected
                                    ) {
                                        Label(title, systemImage: "checkmark")
                                    } else {
                                        Text(title)
                                    }
                                }
                            }

                            if let customPath = CodexExecutableDetection.undetectedCustomPath(
                                pendingExternalPath: codexRuntimeExecutablePath(codexRuntimePendingSelection),
                                detected: detectedCodexExecutables ?? []
                            ) {
                                Button {
                                    setCodexRuntimeSelection(.external(path: customPath))
                                } label: {
                                    Label(
                                        CodexExecutableDetection.menuItemTitle(for: customPath),
                                        systemImage: "checkmark"
                                    )
                                }
                            }

                            Divider()

                            Button("Choose…", action: chooseLocalCodexExecutable)
                        } label: {
                            Text(codexRuntimeMenuLabel)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.top, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .task { await loadDetectedCodexExecutables() }
            }
        }
        .task(id: codexRuntimeSelectionTaskID) {
            await refreshCodexRuntimePreflight()
        }
    }

    var codexRuntimeMenuLabel: String {
        switch codexRuntimePendingSelection {
        case .inherited, .bundled:
            "Included Codex \(CodexRuntimeAuthority.bundledVersion)"
        case let .external(path):
            CodexExecutableDetection.abbreviatedPath(path)
        case .invalidExternalPreference:
            "Invalid custom executable"
        }
    }

    func loadDetectedCodexExecutables() async {
        guard detectedCodexExecutables == nil, !isDetectingCodexExecutables else { return }
        isDetectingCodexExecutables = true
        defer { isDetectingCodexExecutables = false }
        guard !Task.isCancelled, viewModel.isOn(.codex) else { return }
        let detected = await CodexExecutableDetection.detectOnSystem()
        guard !Task.isCancelled, viewModel.isOn(.codex) else { return }
        detectedCodexExecutables = detected
    }

    var codexRuntimeProjection: CodexRuntimePreferences.RuntimeSelectionProjection {
        CodexRuntimePreferences.runtimeSelectionProjection(
            active: codexRuntimeActiveSelection,
            pending: codexRuntimePendingSelection
        )
    }

    var codexCustomRuntimeIsConfigured: Bool {
        codexRuntimeSelectionIsCustom(codexRuntimePendingSelection)
    }

    func codexRuntimeSelectionIsCustom(_ selection: CodexRuntimePreferences.Selection) -> Bool {
        switch selection {
        case .external, .invalidExternalPreference:
            true
        case .inherited, .bundled:
            false
        }
    }

    func codexRuntimeExecutablePath(_ selection: CodexRuntimePreferences.Selection) -> String? {
        switch selection {
        case let .external(path):
            path
        case .inherited, .bundled, .invalidExternalPreference:
            nil
        }
    }

    func codexRuntimeChoiceDescription(
        _ selection: CodexRuntimePreferences.Selection,
        resolution: CodexProviderHelpers.CodexExecutableResolution
    ) -> String {
        switch selection {
        case .inherited, .bundled:
            "Included Codex \(CodexRuntimeAuthority.bundledVersion)"
        case let .external(path):
            if let runtime = resolution.runtime {
                "Custom Codex \(runtime.version) (\(runtime.executableURL.lastPathComponent))"
            } else {
                "Custom Codex (\(URL(fileURLWithPath: path).lastPathComponent))"
            }
        case .invalidExternalPreference:
            "Invalid custom executable preference"
        }
    }

    var codexRuntimeSelectionTaskID: String {
        switch codexRuntimePendingSelection {
        case .inherited:
            "inherited"
        case .bundled:
            "bundled"
        case let .external(path):
            "external:\(path)"
        case .invalidExternalPreference:
            "invalid-external"
        }
    }

    func setCodexRuntimeSelection(_ selection: CodexRuntimePreferences.Selection) {
        CodexRuntimePreferences.setSelection(selection)
        codexRuntimePendingSelection = CodexRuntimePreferences.selection()
    }

    func refreshCodexRuntimePreflight() async {
        guard !Task.isCancelled, viewModel.isOn(.codex) else { return }
        let pendingSelection = codexRuntimePendingSelection
        isLoadingCodexRuntimePreflight = true
        let preflight = await CodexProviderHelpers.preflightCodexRuntimeSettings(
            activeSelection: codexRuntimeActiveSelection,
            pendingSelection: pendingSelection
        )
        guard !Task.isCancelled, viewModel.isOn(.codex), codexRuntimePendingSelection == pendingSelection else { return }
        codexRuntimePreflight = preflight
        isLoadingCodexRuntimePreflight = false
    }

    var codexMCPImportControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(isImportingCodexMCP ? "Importing MCP servers…" : "Import user Codex MCP servers…") {
                confirmsCodexMCPImport = true
            }
            .disabled(isImportingCodexMCP)
            .confirmationDialog("Import user Codex MCP servers?", isPresented: $confirmsCodexMCPImport, titleVisibility: .visible) {
                Button("Import MCP servers") {
                    isImportingCodexMCP = true
                    Task { @MainActor in
                        codexMCPImportStatus = await Task.detached(priority: .userInitiated) {
                            do {
                                let source = CodexUserMCPImport.sourceConfigURL()
                                let result = try CodexIntegrationConfiguration.importUserMCPServers(sourceURL: source)
                                return result.summary + " Existing and reserved entries were preserved. New entries are disabled. Review MCP permissions in Permissions, then start a new session."
                            } catch {
                                // Only our sanitized, content-free errors may reach the UI.
                                return (error as? CodexUserMCPImport.Failure)?.localizedDescription
                                    ?? "MCP import failed. No server definitions are included in this message."
                            }
                        }.value
                        isImportingCodexMCP = false
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Copies new [mcp_servers.name] entries, including credentials, from $CODEX_HOME/config.toml (normally ~/.codex/config.toml) to CE’s private configuration once. New servers start disabled. The source, existing entries and permissions stay unchanged.")
            }
            Text(codexMCPImportStatus ?? codexMCPPendingImport ?? "Import once to manage these servers in Permissions.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task {
            guard !Task.isCancelled, viewModel.isOn(.codex) else { return }
            let summary = await Task.detached(priority: .utility) {
                do {
                    return try CodexUserMCPImport.pendingSummary(sourceURL: CodexUserMCPImport.sourceConfigURL(), destinationURL: CodexIntegrationConfiguration.configURL())
                } catch {
                    return "Could not inspect user Codex MCP server names. Use Import to inspect the source configuration."
                }
            }.value
            guard !Task.isCancelled, viewModel.isOn(.codex) else { return }
            codexMCPPendingImport = summary
        }
    }

    private var codexTestButton: some View {
        VStack(alignment: .leading) {
            Text(ProviderNotice.test).font(.callout)
            ProviderTestButton(provider: "Codex", isLoading: isLoadingCodex) { testCodexConnection() }
                .disabled(codexAccountActionsBlocked)
                .buttonStyle(.bordered)
        }
    }

    var codexCard: some View {
        // A cached hint must not hide manual sign-in while automatic verification is deferred.
        let enabled = viewModel.isOn(.codex)
        let unverified = enabled && AgentOnboardingGate.isSetupPending && !viewModel.isVerifiedContextBuilderProvider(.codexExec)
        let signedIn = viewModel.isCodexConnected && !unverified && activeCodexManagedLoginFlow != .deviceCode
        let unavailable = viewModel.isCodexExecutableUnavailable
        let loginElsewhere = viewModel.codexManagedLoginFlow != nil && activeCodexManagedLoginFlow == nil
        let login = !enabled || loginElsewhere ? nil : ProviderAction.codexSignIn(
            signedIn: signedIn,
            unavailable: unavailable,
            loading: isLoadingCodex,
            flow: activeCodexManagedLoginFlow,
            canAttempt: canStartCodexLogin(.browser),
            action: { startCodexManagedChatgptLogin { url in NSWorkspace.shared.open(url) } }
        )
        return providerCard(
            .codex,
            feature: .codex,
            title: "Codex",
            status: ProviderStatus.codex(
                viewModel.codexConnectionPhase,
                verified: signedIn && viewModel.isVerifiedContextBuilderProvider(.codexExec)
            ),
            saved: viewModel.isCodexConnected || viewModel.managedCodexAccount != nil,
            primary: login,
            infoURL: "https://developers.openai.com/codex/cli/"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if signedIn {
                    if let account = viewModel.managedCodexAccount {
                        codexAccountSummary(account)
                    }

                    VStack(alignment: .leading) {
                        codexTestButton

                        if viewModel.managedCodexAccount?.isConfirmedManagedAuthentication == true {
                            Button(action: requestCodexSignOutConfirmation) {
                                if isSigningOutCodex {
                                    ProgressView()
                                        .scaleEffect(0.6)
                                        .frame(height: 16)
                                } else {
                                    Text("Sign Out")
                                        .foregroundColor(.secondary)
                                }
                            }
                            .disabled(isLoadingCodex || codexAccountActionsBlocked)
                            .buttonStyle(.bordered)
                        }
                    }

                    if case let .connected(resolvedExecutable) = viewModel.codexConnectionPhase,
                       let resolvedExecutable,
                       !resolvedExecutable.isEmpty
                    {
                        Text("Using `\(resolvedExecutable)`")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    codexMCPImportControls
                    directProviderPermissionsSummaryRow(for: .codex)
                } else {
                    if activeCodexManagedLoginFlow == .deviceCode {
                        Button("Cancel Sign-In") { viewModel.cancelSettingsLogin() }
                    } else {
                        Button(CodexManagedAuthRecoveryClassifier.deviceCodeActionTitle) {
                            startCodexManagedChatgptDeviceCodeLogin { url in NSWorkspace.shared.open(url) }
                        }
                        .disabled(!canStartCodexLogin(.deviceCode))
                        .buttonStyle(.bordered)
                    }

                    if let code = viewModel.settingsDeviceCode {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Enter this one-time code on the verification page:")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            VStack(alignment: .leading) {
                                Text(code.userCode)
                                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                Button(copiedDeviceLoginID == viewModel.codexManagedLoginOperationID ? "Copied" : "Copy code") {
                                    guard viewModel.settingsDeviceCode == code else { return }
                                    copyCodexManagedDeviceCode(code.userCode)
                                }
                                .buttonStyle(.bordered)
                                Button("Open verification page") {
                                    guard viewModel.settingsDeviceCode == code else { return }
                                    NSWorkspace.shared.open(code.verificationURL)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(10)
                        .background(Color.secondary.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    if let error = viewModel.codexError, !error.isEmpty {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        if viewModel.isCodexExecutableUnavailable {
                            Text("Choose another executable under Advanced or restore the included runtime, then relaunch the app and sign in.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if let codexStatusText {
                        Text(codexStatusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    codexTestButton
                }

                SavedSubscriptionAccounts(store: viewModel.featureSettings, backend: .codex)
                Button("ChatGPT identity verification ↗") { openURL("https://chatgpt.com/cyber") }.buttonStyle(.link)
                CodexAllowanceView()
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Larger windows use more of your plan per turn. Chats following Global Default change on the next turn.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("Context window", selection: Binding(
                        get: { CodexContextWindowPreferences.selection(raw: codexContextWindowSelectionRaw) },
                        set: { CodexContextWindowPreferences.setSelection($0) }
                    )) {
                        ForEach(CodexContextWindowPreferences.Selection.allCases, id: \.self) { selection in
                            Text(selection.label).tag(selection)
                        }
                    }
                }
                Divider()
                codexRuntimeSelectionControl
            }
        }
    }

    // MARK: - OpenCode Card

    private func discoveryCard(
        _ card: CLIProviderCard,
        provider: AgentProviderKind,
        feature: OptionalFeature,
        saved: Bool,
        infoURL: String,
        setup: String,
        error: String?,
        checking: Bool,
        discovering: Bool = false,
        check: @escaping () -> Void,
        disconnect: @escaping () -> Void,
        @ViewBuilder connectedDetails: @escaping () -> some View
    ) -> some View {
        let enabled = viewModel.isOn(feature)
        let connected = enabled && viewModel.directConnectedCLIProviders.contains(provider)
        let row = ProviderDiscovery(
            enabled: enabled,
            verified: connected && viewModel.isVerifiedContextBuilderProvider(provider),
            checking: checking,
            discovering: discovering,
            error: error,
            check: check
        )
        return providerCard(
            card,
            feature: feature,
            title: provider.displayName,
            status: row.status,
            saved: saved,
            notice: provider == .grokBuild ? ProviderNotice.grokCLI : nil,
            primary: row.primary,
            infoURL: infoURL
        ) {
            if let error, !error.isEmpty {
                Text(error).foregroundStyle(.red)
            }
            if connected {
                if row.primary == nil {
                    Button("Check Connection", action: check).disabled(checking || discovering)
                }
                connectedDetails()
                Button("Disconnect", action: disconnect)
            } else {
                Text(setup)
            }
        }
    }

    var openCodeCard: some View {
        discoveryCard(
            .openCode,
            provider: .openCode,
            feature: .openCode,
            saved: viewModel.isOpenCodeConnected,
            infoURL: "https://opencode.ai/",
            setup: "Run opencode auth login in Terminal.",
            error: viewModel.openCodeError,
            checking: isLoadingOpenCode,
            check: testOpenCodeConnection,
            disconnect: disconnectOpenCode
        ) {
            Text(openCodeModelSummary)
            Text("Headless runs disable native tools.")
            directProviderPermissionsSummaryRow(for: .openCode)
        }
    }

    var openCodeModelSummary: String {
        let options = viewModel.availableOpenCodeModelOptions
        let count = options.count
        if count == 0 {
            return "Model discovery will refresh in the background."
        }
        let groupedBaseCount = AgentModelCatalog.openCodeMenu(for: options).groups.count
        if groupedBaseCount > 0, groupedBaseCount < count {
            return "\(count) models discovered across \(groupedBaseCount) base models."
        }
        return count == 1 ? "1 model discovered." : "\(count) models discovered."
    }

    // MARK: - Antigravity Card

    static func antigravityCLISetupNotice(for product: MCPFilesystemIdentity.Product) -> String {
        SettingsTab.showsBuiltInChatModelSettings(for: product)
            ? "Install and sign in with agy to also use Antigravity in Oracle and Built-in Chat."
            : "Install and sign in with agy to also use Antigravity in Oracle."
    }

    var antigravityCard: some View {
        let installed = viewModel.isAntigravityRuntimeInstalled
        let known = viewModel.isCLIAvailabilityInitialized
        let check = ProviderAction("Check Connection", disabled: viewModel.isTestingAntigravity || !installed) {
            Task { await viewModel.testAntigravityConnection() }
        }
        let install = ProviderAction("Install Managed Runtime", disabled: isLoadingAntigravity, action: installAntigravity)
        let connected = viewModel.isAntigravityConnected
        let status: String = if isLoadingAntigravity {
            "Installing…"
        } else if viewModel.isTestingAntigravity {
            "Checking…"
        } else if !known {
            "Not checked"
        } else if !installed {
            "Runtime not found"
        } else if viewModel.antigravityError != nil {
            "Check failed"
        } else {
            viewModel.antigravitySetupStatus.rawValue
        }

        return providerCard(
            .antigravity,
            feature: .antigravity,
            title: "Google Antigravity",
            status: status,
            notice: viewModel.isOn(.antigravity) ? antigravityNotice : nil,
            primary: !known || connected ? nil : installed ? check : install,
            infoURL: "https://antigravity.google/docs/cli/acp"
        ) {
            VStack(alignment: .leading) {
                if connected {
                    Button(check.title) { check.run?() }.disabled(check.run == nil)
                }
                if let error = viewModel.antigravityError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                } else if viewModel.isAntigravityConnected {
                    let count = AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: .antigravity)?.options.count ?? 0
                    Text("\(count) selectable models")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if known, !installed {
                    Text("Or install the Antigravity CLI and run `agy` to sign in with Google.")
                }

                if viewModel.isAntigravityConnected {
                    directProviderPermissionsSummaryRow(for: .antigravity)
                }

                if !viewModel.isAntigravityCLIInstalled, installed {
                    Text(Self.antigravityCLISetupNotice(for: MCPFilesystemIdentity.current.product))
                }
            }
        }
    }

    private var antigravityNotice: String? {
        if viewModel.isAntigravityCLIInstalled {
            return "Checking may open Google sign-in. Chat, Oracle and Context Builder use an empty folder. CLI settings still apply. Allowed global hooks and tools may run without asking even if the response is rejected."
        }
        return viewModel.isAntigravityRuntimeInstalled ? "Checking may open Google sign-in. You can also sign in from Agent Mode." : nil
    }

    private func installAntigravity() {
        isLoadingAntigravity = true
        Task {
            do {
                _ = try await AntigravityRuntimeManager.shared.install()
                await viewModel.refreshDirectCLIProviderConnectionState(afterProviderChange: true)
                await MainActor.run {
                    isLoadingAntigravity = false
                    alertMessage = "Antigravity installed. Sign in with Google when you start your first session."
                    showAlert = true
                }
            } catch {
                await MainActor.run {
                    isLoadingAntigravity = false
                    alertMessage = error.localizedDescription
                    showAlert = true
                }
            }
        }
    }

    var devinCard: some View {
        let enabled = viewModel.isOn(.devin)
        let installed = enabled && viewModel.directConnectedCLIProviders.contains(.devin)
        let status: String = if isLoadingDevin {
            "Checking…"
        } else if !enabled {
            "Disabled"
        } else if installed {
            "Installed"
        } else {
            viewModel.isCLIAvailabilityInitialized ? "CLI not found" : "Not checked"
        }
        let check = ProviderAction("Check Installation", disabled: isLoadingDevin, action: checkDevin)
        return providerCard(
            .devin,
            feature: .devin,
            title: "Devin",
            status: status,
            primary: installed ? nil : check,
            infoURL: "https://docs.devin.ai/cli/acp/zed"
        ) {
            VStack(alignment: .leading) {
                if installed {
                    Text("Sign in through Devin. Devin manages its tools; the app controls launch permissions.")
                    HStack(spacing: 10) {
                        Button {
                            viewModel.refreshDevinModels(force: true)
                        } label: {
                            if viewModel.isDiscoveringDevinModels {
                                ProgressView().scaleEffect(0.6).frame(height: 16)
                            } else {
                                Label("Refresh Models", systemImage: "arrow.clockwise")
                            }
                        }
                        .disabled(viewModel.isDiscoveringDevinModels)
                        .buttonStyle(.bordered)

                        if let message = viewModel.devinModelDiscoveryMessage {
                            Text(message)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    directProviderPermissionsSummaryRow(for: .devin)
                } else {
                    Text("Install and sign in to Devin, then make sure `devin acp` is available.")
                }
            }
        }
    }

    private func checkDevin() {
        isLoadingDevin = true
        Task {
            defer { isLoadingDevin = false }
            do {
                try await viewModel.connectDevin()
            } catch {
                alertMessage = error.asFriendlyString()
                showAlert = true
            }
        }
    }

    var grokBuildCard: some View {
        discoveryCard(
            .grokBuild,
            provider: .grokBuild,
            feature: .grokBuild,
            saved: viewModel.isGrokBuildConnected,
            infoURL: "https://docs.x.ai/build/overview",
            setup: "Use the xAI installer or npm i -g @xai-official/grok. Run grok login or add a Grok key in API keys.",
            error: viewModel.grokBuildError,
            checking: isLoadingGrokBuild,
            check: testGrokBuildConnection,
            disconnect: disconnectGrokBuild
        ) {
            Text(grokBuildModelSummary)
            Text("Agent Mode and headless tasks use `grok agent stdio` with MCP tools.")
            directProviderPermissionsSummaryRow(for: .grokBuild)
        }
    }

    var grokBuildModelSummary: String {
        let options = viewModel.availableGrokBuildModelOptions
        let count = options.count
        if count <= 1 {
            return "Using Grok's configured default model; dynamic model discovery will refresh in the background."
        }
        return "\(count) models available (including Default)."
    }

    // MARK: - Cursor CLI / ACP card

    var cursorCard: some View {
        discoveryCard(
            .cursor,
            provider: .cursor,
            feature: .cursor,
            saved: viewModel.isCursorConnected,
            infoURL: "https://cursor.com/cli",
            setup: "Complete Cursor login or set CURSOR_API_KEY or CURSOR_AUTH_TOKEN. Agent Mode and chat default to Auto.",
            error: viewModel.cursorError,
            checking: isLoadingCursor,
            discovering: viewModel.isDiscoveringCursorModels,
            check: testCursorConnection,
            disconnect: disconnectCursor
        ) {
            HStack(spacing: 10) {
                Button {
                    viewModel.refreshCursorModels()
                } label: {
                    if viewModel.isDiscoveringCursorModels {
                        ProgressView().scaleEffect(0.6).frame(height: 16)
                    } else {
                        Label("Refresh Models", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(viewModel.isDiscoveringCursorModels || isLoadingCursor)
                .buttonStyle(.bordered)

                if let message = viewModel.cursorModelDiscoveryMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Text(cursorModelSummary)
            Text("Only Agent Mode and headless runs get MCP tools.")
            directProviderPermissionsSummaryRow(for: .cursor)
        }
    }

    var cursorModelSummary: String {
        let options = viewModel.availableCursorModelOptions
        let count = options.count
        if count == 0 {
            return "Using Auto fallback; dynamic model discovery will refresh in the background."
        }
        func normalizedCursorModelAlias(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let base = trimmed.firstIndex(of: "[").map { String(trimmed[..<$0]) } ?? trimmed
            return base.replacingOccurrences(of: " ", with: "-")
        }
        let hasComposer2 = options.contains { option in
            normalizedCursorModelAlias(option.rawValue) == AgentModel.cursorComposer2.rawValue
                || normalizedCursorModelAlias(option.displayName) == AgentModel.cursorComposer2.rawValue
        }
        let base = count == 1 ? "1 model available." : "\(count) models available."
        return hasComposer2 ? "\(base) Composer 2 is available when selected." : "\(base) Auto is the built-in fallback."
    }
}

extension ProviderAction {
    static func codexSignIn(
        signedIn: Bool,
        unavailable: Bool,
        loading: Bool,
        flow: CodexManagedLoginFlow?,
        canAttempt: Bool,
        action: @escaping () -> Void
    ) -> Self? {
        guard !signedIn, !unavailable else { return nil }
        return Self(
            flow == .browser ? "Signing in…" : "Sign in with ChatGPT",
            disabled: loading || flow == .browser || (flow == nil && !canAttempt),
            action: action
        )
    }
}

struct ProviderDiscovery {
    let status: String
    let primary: ProviderAction?

    init(enabled: Bool, verified: Bool, checking: Bool, discovering: Bool, error: String?, check: @escaping () -> Void) {
        let failed = error?.isEmpty == false
        guard enabled else {
            status = "Off"
            primary = nil
            return
        }
        if checking {
            status = "Checking…"
        } else if failed {
            status = "Check failed"
        } else {
            status = verified ? "Connected" : "Not checked"
        }
        primary = verified && !failed ? nil : ProviderAction(
            "Check Connection",
            disabled: checking || discovering,
            action: check
        )
    }
}
