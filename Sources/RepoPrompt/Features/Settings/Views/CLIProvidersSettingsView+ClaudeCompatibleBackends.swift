import AppKit
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptProcess
import SwiftUI

extension CLIProvidersSettingsView {
    var claudeCompatibleBackendsSection: some View {
        VStack(alignment: .leading) {
            Text("These connectors use the Claude Code CLI with each provider’s key, not your Claude login. Charges may apply.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            claudeCompatibleBackendCard(for: .glmZAI, name: "Z.ai")
            Divider()
            claudeCompatibleBackendCard(for: .kimi, name: "Kimi Code")
            Divider()
            claudeCompatibleBackendCard(for: .custom, name: "Custom")
        }
    }

    private func claudeCompatibleBackendCard(for id: ClaudeCodeCompatibleBackendID, name: String) -> some View {
        // Only the loader should fall back to the store: reading an uncached config can migrate it.
        let config = viewModel.compatibleBackendConfigs[id]
        let title = config.map { $0.normalizedDisplayName == id.defaultDisplayName ? name : "\(name) · \($0.normalizedDisplayName)" } ?? name
        let revoke: (() -> Void)?
        if id == .custom, let config, config.isEnabled {
            revoke = { setCustomPermission(false, for: config) }
        } else {
            revoke = nil
        }
        return providerCard(
            .backend(id),
            feature: id.connectorFeature,
            title: title,
            status: ProviderStatus.backend(
                config,
                cli: viewModel.claudeCodeCLIStatus,
                hasSecret: viewModel.compatibleBackendSecretPresence[id],
                active: viewModel.agentAvailability.isCompatibleBackendConfigured(id),
                testing: testingCompatibleBackends[id] != nil,
                passed: viewModel.compatibleBackendLastTestResult[id]?.isSuccess
            ),
            saved: config.map { $0 != id.defaultPreset } ?? false,
            notice: id == .glmZAI ? ProviderNotice.zai : id == .custom ? ProviderNotice.endpoint : nil,
            revokeEndpoint: revoke,
            infoURL: claudeCompatibleBackendInfoURL(for: id)
        ) {
            if let config {
                if config.normalizedDisplayName == id.defaultDisplayName {
                    Text("Agent Mode: \(config.normalizedDisplayName)").foregroundStyle(.secondary)
                }
                if id != .custom {
                    Text(ProviderNotice.endpoint).fixedSize(horizontal: false, vertical: true)
                }
                claudeCompatibleBackendKeySection(for: id, config: config)
                claudeCompatibleBackendBehaviorSection(for: id, config: config)
                if id != .custom {
                    claudeCompatibleAdvancedBlock(backendID: id, isExpanded: id == .glmZAI ? $isGLMAdvancedExpanded : $isKimiAdvancedExpanded)
                }
                claudeCompatibleBackendTestSection(for: id, config: config)
            } else {
                Text("Waiting for saved settings…").foregroundStyle(.secondary)
            }
        }
    }

    func claudeCompatibleBackendInfoURL(for backendID: ClaudeCodeCompatibleBackendID) -> String? {
        switch backendID {
        case .glmZAI:
            "https://z.ai/manage-apikey/apikey-list"
        case .kimi:
            "https://www.kimi.com/code/console"
        case .custom:
            nil
        }
    }

    @ViewBuilder
    func claudeCompatibleBackendTestSection(
        for backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> some View {
        let isTesting = testingCompatibleBackends[backendID] != nil
        let result = viewModel.compatibleBackendLastTestResult[backendID]
        let canAttempt = config.isEnabled && !viewModel.claudeCodeCLIStatus.isKnownMissing && viewModel.canTestCompatibleBackend(backendID)
        VStack(alignment: .leading, spacing: 8) {
            Text(ProviderNotice.test).font(.callout)
            HStack(spacing: 8) {
                ProviderTestButton(provider: config.normalizedDisplayName, isLoading: isTesting) {
                    testCompatibleBackend(backendID)
                }
                .disabled(isTesting || !canAttempt)
                .buttonStyle(.bordered)
                .onDisappear { testingCompatibleBackends[backendID]?.cancel() }
                .onChange(of: canAttempt) { _, allowed in
                    if !allowed {
                        testingCompatibleBackends[backendID]?.cancel()
                    }
                }

                Spacer()
            }

            if isTesting {
                Text("Routing a minimal message through \(config.normalizedDisplayName)…")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else if let result {
                Label(result.displayMessage, systemImage: resultIcon(for: result))
                    .font(.caption)
                    .foregroundColor(resultTint(for: result))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(
                    canAttempt
                        ? "Uses the same environment overrides as Agent Mode."
                        : compatibleBackendTestDisabledReason(for: backendID)
                )
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func compatibleBackendTestDisabledReason(for backendID: ClaudeCodeCompatibleBackendID) -> String {
        let config = viewModel.compatibleBackendConfig(for: backendID)
        if backendID == .custom, !config.isEnabled {
            return "Allow this endpoint before testing."
        }
        if viewModel.claudeCodeCLIStatus.isKnownMissing {
            return "Install Claude Code CLI before testing this backend."
        }
        if !config.isValid {
            return "Complete the backend configuration before testing."
        }
        if !viewModel.compatibleBackendHasSecret(backendID) {
            return "Save an API key before testing this backend."
        }
        return "Complete setup before testing this backend."
    }

    func resultIcon(for result: ClaudeCompatibleBackendTestResult) -> String {
        result.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    func resultTint(for result: ClaudeCompatibleBackendTestResult) -> Color {
        result.isSuccess ? .green : .red
    }

    // MARK: Key entry section

    @ViewBuilder
    func claudeCompatibleBackendKeySection(
        for backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> some View {
        switch backendID {
        case .glmZAI:
            glmKeySection
        case .kimi:
            kimiKeySection(config: config)
        case .custom:
            customKeySection(config: config)
        }
    }

    var glmKeySection: some View {
        let hasSecret = viewModel.compatibleBackendHasSecret(.glmZAI)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: hasSecret ? "checkmark.circle.fill" : "key.fill")
                    .font(.system(size: 12))
                    .foregroundColor(hasSecret ? .green : .secondary)
                Text("Z.ai API Key")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
                if isLoadingZAI {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(height: 16)
                } else if hasSecret {
                    Text("Saved")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }

            SecureField("Enter Z.ai API key", text: $viewModel.zaiApiKey)
                .textFieldStyle(RoundedBorderTextFieldStyle())

            HStack(spacing: 10) {
                ProviderTestButton(
                    provider: "Z.ai Coding Plan",
                    savesSettings: true,
                    detail: "If the plan check fails and other API providers are enabled, this also tests the key with the general Z.ai API.",
                    action: validateAndSaveZAIKey
                )
                .disabled(viewModel.zaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoadingZAI)
                .buttonStyle(.bordered)

                Button(action: deleteZAIKey) {
                    Text("Delete")
                        .frame(maxWidth: .infinity)
                }
                // Enabled whenever a stored key exists, regardless of the current editable text buffer.
                .disabled(!hasSecret || isLoadingZAI)
                .buttonStyle(.bordered)
            }

            codingPlanFootnote(
                provider: "Z.ai",
                url: "https://z.ai/subscribe",
                linkLabel: "View Z.ai plans"
            )
        }
    }

    func kimiKeySection(config: ClaudeCodeCompatibleBackendConfig) -> some View {
        let hasSecret = viewModel.compatibleBackendHasSecret(.kimi)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: hasSecret ? "checkmark.circle.fill" : "key.fill")
                    .font(.system(size: 12))
                    .foregroundColor(hasSecret ? .green : .secondary)
                Text(keyFieldLabel(for: config.auth))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
                if isSavingKimiSecret {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(height: 16)
                } else if hasSecret {
                    Text("Saved")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }

            SecureField("Enter Kimi API key", text: $kimiSecretInput)
                .textFieldStyle(RoundedBorderTextFieldStyle())

            HStack(spacing: 10) {
                Button(action: { saveCompatibleBackendSecret(for: .kimi) }) {
                    Text(hasSecret ? "Change" : "Save")
                        .frame(maxWidth: .infinity)
                }
                .disabled(kimiSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSavingKimiSecret)
                .buttonStyle(.bordered)

                Button(action: { deleteCompatibleBackendSecret(for: .kimi) }) {
                    Text("Delete")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!hasSecret || isSavingKimiSecret)
                .buttonStyle(.bordered)
            }

            codingPlanFootnote(
                provider: "Kimi",
                url: "https://www.kimi.com/membership/pricing?from=kfc_membership_topbar",
                linkLabel: "View Kimi plans"
            )
        }
    }

    /// Compact footnote showing that the Claude-compatible backend works with the provider's
    /// coding-plan subscription, with a pricing link. Rendered below the API-key entry row
    /// in both the Kimi and GLM sections.
    ///
    /// SEARCH-HELPER: Kimi coding plan pricing link, Z.ai coding plan pricing link,
    /// Claude-compatible backend subscription footnote
    func codingPlanFootnote(
        provider: String,
        url: String,
        linkLabel: String
    ) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Text("Works with your \(provider) coding-plan subscription.")
                .font(.caption)
                .foregroundColor(.secondary)
            Button(action: { openURL(url) }) {
                HStack(spacing: 3) {
                    Text(linkLabel)
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9))
                }
                .font(.caption)
                .foregroundColor(.accentColor)
            }
            .buttonStyle(PlainButtonStyle())
            .hoverTooltip("Open \(provider)'s pricing page")
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func setCustomPermission(_ allowed: Bool, for config: ClaudeCodeCompatibleBackendConfig) {
        guard var current = viewModel.compatibleBackendConfigs[.custom],
              current.baseURL == config.baseURL, current.isEnabled != allowed else { return }
        if allowed {
            guard viewModel.isOn(.customClaudeCompatible), current.normalizedBaseURL != nil else { return }
        }
        current.isEnabled = allowed
        viewModel.saveCompatibleBackendConfig(current)
    }

    func customKeySection(config: ClaudeCodeCompatibleBackendConfig) -> some View {
        let hasSecret = viewModel.compatibleBackendHasSecret(.custom)
        return VStack(alignment: .leading, spacing: 8) {
            // Display name
            VStack(alignment: .leading, spacing: 4) {
                Text("Display name")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("CC Custom", text: Binding(
                    get: { viewModel.compatibleBackendConfig(for: .custom).displayName },
                    set: { newValue in
                        var updated = viewModel.compatibleBackendConfig(for: .custom)
                        updated.displayName = newValue
                        viewModel.saveCompatibleBackendConfig(updated)
                    }
                ))
                .textFieldStyle(RoundedBorderTextFieldStyle())
            }

            // Base URL
            VStack(alignment: .leading, spacing: 4) {
                Text("Base URL")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("https://api.example.com/anthropic", text: Binding(
                    get: { viewModel.compatibleBackendConfig(for: .custom).baseURL },
                    set: { newValue in
                        guard var updated = viewModel.compatibleBackendConfigs[.custom], updated.baseURL != newValue else { return }
                        updated.isEnabled = false
                        updated.httpCredentialConsentEndpoint = nil
                        updated.baseURL = newValue
                        viewModel.saveCompatibleBackendConfig(updated)
                    }
                ))
                .textFieldStyle(RoundedBorderTextFieldStyle())
            }

            customBackendLimitField("Request timeout (milliseconds)", keyPath: \.requestTimeoutMilliseconds, isTimeout: true)
            customBackendLimitField("Context window (tokens)", keyPath: \.contextWindowTokens)
            compatibleHTTPConsentView(for: .custom)
            CustomEndpointPermission(config: config) { setCustomPermission($0, for: config) }
                .id(config.baseURL)

            // Auth style picker
            VStack(alignment: .leading) {
                Text("Auth header")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("", selection: Binding(
                    get: { viewModel.compatibleBackendConfig(for: .custom).auth },
                    set: { newValue in
                        var updated = viewModel.compatibleBackendConfig(for: .custom)
                        updated.auth = newValue
                        viewModel.saveCompatibleBackendConfig(updated)
                    }
                )) {
                    Text("ANTHROPIC_API_KEY").tag(ClaudeCodeCompatibleBackendConfig.Auth.anthropicAPIKey)
                    Text("ANTHROPIC_AUTH_TOKEN").tag(ClaudeCodeCompatibleBackendConfig.Auth.anthropicAuthToken)
                }
                .pickerStyle(.menu)
            }

            // API key field
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: hasSecret ? "checkmark.circle.fill" : "key.fill")
                        .font(.system(size: 12))
                        .foregroundColor(hasSecret ? .green : .secondary)
                    Text(keyFieldLabel(for: config.auth))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    if isSavingCustomSecret {
                        ProgressView()
                            .scaleEffect(0.7)
                            .frame(height: 16)
                    } else if hasSecret {
                        Text("Saved")
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                }

                SecureField("Enter API key", text: $customSecretInput)
                    .textFieldStyle(RoundedBorderTextFieldStyle())

                HStack(spacing: 10) {
                    Button(action: { saveCompatibleBackendSecret(for: .custom) }) {
                        Text(hasSecret ? "Change" : "Save")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(customSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSavingCustomSecret)
                    .buttonStyle(.bordered)

                    Button(action: { deleteCompatibleBackendSecret(for: .custom) }) {
                        Text("Delete")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!hasSecret || isSavingCustomSecret)
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    func keyFieldLabel(for auth: ClaudeCodeCompatibleBackendConfig.Auth) -> String {
        switch auth {
        case .anthropicAPIKey:
            "API Key"
        case .anthropicAuthToken:
            "Auth Token"
        }
    }

    // MARK: Model behavior section

    @ViewBuilder
    func claudeCompatibleBackendBehaviorSection(
        for backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> some View {
        switch backendID {
        case .glmZAI:
            claudeCompatibleSlotMappingEditor(
                backendID: .glmZAI,
                config: config,
                resetTitle: "Reset Z.ai Settings (Keep Key)"
            )
        case .kimi:
            claudeCompatibleNoModelRow()
        case .custom:
            customBehaviorSection(config: config)
        }
    }

    func claudeCompatibleNoModelRow() -> some View {
        Text("The backend selects the model. No `--model` flag or Claude effort level is sent.")
            .font(.caption)
    }

    func customBehaviorSection(config: ClaudeCodeCompatibleBackendConfig) -> some View {
        let behaviorBinding = Binding<CustomBehaviorChoice>(
            get: {
                switch viewModel.compatibleBackendConfig(for: .custom).modelBehavior {
                case .noModel:
                    .noModel
                case .claudeSlotMapping:
                    .claudeSlotMapping
                }
            },
            set: { newValue in
                var updated = viewModel.compatibleBackendConfig(for: .custom)
                switch newValue {
                case .noModel:
                    updated.modelBehavior = .noModel
                case .claudeSlotMapping:
                    if case .claudeSlotMapping = updated.modelBehavior {
                        // keep existing mapping
                    } else {
                        if case let .claudeSlotMapping(preset) = ClaudeCodeCompatibleBackendID.glmZAI.defaultPreset.modelBehavior {
                            updated.modelBehavior = .claudeSlotMapping(preset)
                        } else {
                            updated.modelBehavior = .claudeSlotMapping(
                                .init(haiku: "", sonnet: "", opus: "")
                            )
                        }
                    }
                }
                viewModel.saveCompatibleBackendConfig(updated)
            }
        )

        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading) {
                Text("Model behavior")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Picker("", selection: behaviorBinding) {
                    Text("No model flag").tag(CustomBehaviorChoice.noModel)
                    Text("Claude slot mappings").tag(CustomBehaviorChoice.claudeSlotMapping)
                }
                .pickerStyle(.menu)
            }

            switch config.modelBehavior {
            case .noModel:
                claudeCompatibleNoModelRow()
            case .claudeSlotMapping:
                claudeCompatibleSlotMappingEditor(
                    backendID: .custom,
                    config: config,
                    resetTitle: "Reset Custom Settings (Keep Key)"
                )
            }
        }
    }

    private enum CustomBehaviorChoice: Hashable {
        case noModel
        case claudeSlotMapping
    }

    func claudeCompatibleSlotMappingEditor(
        backendID: ClaudeCodeCompatibleBackendID,
        config: ClaudeCodeCompatibleBackendConfig,
        resetTitle: String
    ) -> some View {
        let mapping: ClaudeCodeCompatibleBackendConfig.ClaudeSlotMapping = {
            if case let .claudeSlotMapping(existing) = config.modelBehavior {
                return existing
            }
            if case let .claudeSlotMapping(preset) = ClaudeCodeCompatibleBackendID.glmZAI.defaultPreset.modelBehavior {
                return preset
            }
            return .init(haiku: "", sonnet: "", opus: "")
        }()

        func updateSlot(_ slot: ClaudeSlot, value: String) {
            var updated = viewModel.compatibleBackendConfig(for: backendID)
            var editableMapping: ClaudeCodeCompatibleBackendConfig.ClaudeSlotMapping = {
                if case let .claudeSlotMapping(current) = updated.modelBehavior {
                    return current
                }
                return mapping
            }()
            switch slot {
            case .haiku: editableMapping.haiku = value
            case .sonnet: editableMapping.sonnet = value
            case .opus: editableMapping.opus = value
            }
            updated.modelBehavior = .claudeSlotMapping(editableMapping)
            viewModel.saveCompatibleBackendConfig(updated)
        }

        let haikuEmpty = mapping.haiku.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let sonnetEmpty = mapping.sonnet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let opusEmpty = mapping.opus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Text("Claude slot → Backend model ID")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
            }

            slotEditorRow(label: "Haiku", value: Binding(
                get: { mapping.haiku },
                set: { updateSlot(.haiku, value: $0) }
            ), isEmpty: haikuEmpty, placeholder: "e.g. glm-4.5-air")

            slotEditorRow(label: "Sonnet", value: Binding(
                get: { mapping.sonnet },
                set: { updateSlot(.sonnet, value: $0) }
            ), isEmpty: sonnetEmpty, placeholder: "e.g. glm-5.2[1m]")

            slotEditorRow(label: "Opus", value: Binding(
                get: { mapping.opus },
                set: { updateSlot(.opus, value: $0) }
            ), isEmpty: opusEmpty, placeholder: "e.g. glm-5.2[1m]")

            if haikuEmpty || sonnetEmpty || opusEmpty {
                Text("All three slots must be filled for the backend to launch.")
                    .font(.caption)
                    .foregroundColor(.red)
            }

            HStack {
                Button(action: { viewModel.resetCompatibleBackendPreset(backendID) }) {
                    Text(resetTitle)
                }
                .buttonStyle(.bordered)
                Spacer()
            }
        }
    }

    private enum ClaudeSlot {
        case haiku, sonnet, opus
    }

    func slotEditorRow(
        label: String,
        value: Binding<String>,
        isEmpty: Bool,
        placeholder: String
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .frame(width: 56, alignment: .leading)
                .foregroundColor(.primary)
            TextField(placeholder, text: value)
                .textFieldStyle(RoundedBorderTextFieldStyle())
            if isEmpty {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundColor(.red)
                    .font(.system(size: 11))
            }
        }
    }

    func customBackendLimitField(
        _ title: String,
        keyPath: WritableKeyPath<ClaudeCodeCompatibleBackendConfig, Int?>,
        isTimeout: Bool = false
    ) -> some View {
        CompatibleBackendLimitField(title: title, isTimeout: isTimeout, value: Binding(
            get: { viewModel.compatibleBackendConfig(for: .custom)[keyPath: keyPath] },
            set: { value in
                var config = viewModel.compatibleBackendConfig(for: .custom)
                config[keyPath: keyPath] = value
                viewModel.saveCompatibleBackendConfig(config)
            }
        ))
    }

    // MARK: Advanced disclosure (base URL + auth style) for presets

    func claudeCompatibleAdvancedBlock(backendID: ClaudeCodeCompatibleBackendID, isExpanded: Binding<Bool>) -> some View {
        DisclosureGroup("Advanced", isExpanded: isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Display name")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField(backendID.defaultDisplayName, text: Binding(
                        get: { viewModel.compatibleBackendConfig(for: backendID).displayName },
                        set: { newValue in
                            var updated = viewModel.compatibleBackendConfig(for: backendID)
                            updated.displayName = newValue
                            viewModel.saveCompatibleBackendConfig(updated)
                        }
                    ))
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Base URL")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField(backendID.defaultPreset.baseURL, text: Binding(
                        get: { viewModel.compatibleBackendConfig(for: backendID).baseURL },
                        set: { newValue in
                            var updated = viewModel.compatibleBackendConfig(for: backendID)
                            updated.baseURL = newValue
                            viewModel.saveCompatibleBackendConfig(updated)
                        }
                    ))
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                }

                compatibleHTTPConsentView(for: backendID)

                VStack(alignment: .leading) {
                    Text("Auth header")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Picker("", selection: Binding(
                        get: { viewModel.compatibleBackendConfig(for: backendID).auth },
                        set: { newValue in
                            var updated = viewModel.compatibleBackendConfig(for: backendID)
                            updated.auth = newValue
                            viewModel.saveCompatibleBackendConfig(updated)
                        }
                    )) {
                        Text("ANTHROPIC_API_KEY").tag(ClaudeCodeCompatibleBackendConfig.Auth.anthropicAPIKey)
                        Text("ANTHROPIC_AUTH_TOKEN").tag(ClaudeCodeCompatibleBackendConfig.Auth.anthropicAuthToken)
                    }
                    .pickerStyle(.menu)
                }

                if backendID == .kimi {
                    Button("Reset Kimi Settings (Keep Key)") { viewModel.resetCompatibleBackendPreset(backendID) }
                }
            }
        }
    }

    var claudeCodePromptSettingsDisclosure: some View {
        DisclosureGroup("System prompt packaging", isExpanded: $isClaudePromptSettingsExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                Picker("Prompt delivery", selection: Binding(
                    get: { claudeNativePromptMode },
                    set: { newValue in
                        claudeNativePromptMode = newValue
                        providerPermissionsVM.applyClaudeToolSettingMutation(
                            .agentModePromptDelivery(delivery: newValue)
                        )
                    }
                )) {
                    ForEach(ClaudeAgentToolPreferences.AgentModePromptDelivery.allCases, id: \.rawValue) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                Text(claudeNativePromptMode.detailText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct CustomEndpointPermission: View {
    let config: ClaudeCodeCompatibleBackendConfig
    let setPermission: (Bool) -> Void
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if config.isEnabled {
                Text("Endpoint allowed: \(config.baseURL)")
                Button("Revoke endpoint permission", role: .destructive) { setPermission(false) }
            } else {
                Button("Allow this endpoint…") { confirming = true }
                    .disabled(config.normalizedBaseURL == nil)
                    .confirmationDialog("Allow this endpoint?", isPresented: $confirming, titleVisibility: .visible) {
                        Button("Allow this endpoint") { setPermission(true) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("\(config.baseURL)\n\n\(ProviderNotice.endpoint)")
                    }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CompatibleBackendLimitField: View {
    let title: String
    let isTimeout: Bool
    @Binding var value: Int?
    @State private var input = ""

    private var trimmedInput: String {
        input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var allowedRange: ClosedRange<Int> {
        isTimeout ? ClaudeCompatibleBackendLimits.requestTimeoutMilliseconds : ClaudeCompatibleBackendLimits.contextWindowTokens
    }

    private var isValid: Bool {
        trimmedInput.isEmpty || Int(trimmedInput).map(allowedRange.contains) == true
    }

    private var helpText: String {
        guard isValid else {
            return isTimeout
                ? "Enter 1000–2147483647 milliseconds. For 10 minutes enter 600000, not 600. Change not saved."
                : "Enter 1–2147483647 tokens. Change not saved."
        }
        if isTimeout {
            return "Default: 600000 ms (10 min). Values are milliseconds, not seconds. Applies to new launches."
        }
        return "Default for unrecognized IDs: 200K tokens. One window applies to all three slots on new launches. IDs with [1m], bare claude- names, and recognized Claude models follow Claude Code’s own window rules."
    }

    private var unusualWindow: Bool {
        guard !isTimeout, let window = Int(trimmedInput), isValid else { return false }
        return !(4096 ... 1_000_000).contains(window)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            TextField(isTimeout ? "600000 ms (10 min)" : "200000 tokens (200K)", text: Binding(
                get: { input },
                set: { newInput in
                    input = newInput
                    guard isValid else { return }
                    value = Int(trimmedInput)
                }
            ))
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .onAppear { input = value.map(String.init) ?? "" }
                .onChange(of: value) { _, newValue in
                    input = newValue.map(String.init) ?? ""
                }
            Text(helpText + " Leave blank to use the default.")
                .font(.caption)
                .foregroundColor(isValid ? .secondary : .red)
                .fixedSize(horizontal: false, vertical: true)
            if unusualWindow {
                Text("Outside the typical 4K–1M range; verify the server’s real context limit. This does not set an auto-compaction threshold.")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension ProviderStatus {
    static func backend(
        _ config: ClaudeCodeCompatibleBackendConfig?,
        cli: ClaudeCodeCLIStatus,
        hasSecret: Bool?,
        active: Bool,
        testing: Bool,
        passed: Bool?
    ) -> String {
        guard let config else { return "Not checked" }
        guard config.isEnabled else { return "Setup needed" }
        if testing {
            return "Testing…"
        }
        if cli.isKnownMissing {
            return "Claude CLI not found"
        }
        guard let hasSecret else { return "Not checked" }
        guard hasSecret else { return "Needs API key" }
        if !active {
            if !config.isValid {
                return "Incomplete"
            }
            if let passed {
                return passed ? "Test passed · Not active" : "Test failed"
            }
            return "Not active"
        }
        if passed == false {
            return "Active · Test failed"
        }
        if !cli.binaryPresent {
            return "Active · CLI unverified"
        }
        return passed == true ? "Active · Tested" : "Active"
    }
}
