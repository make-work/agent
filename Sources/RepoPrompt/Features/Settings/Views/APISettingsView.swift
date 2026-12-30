import AppKit
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import RepoPromptShared
import SwiftUI

struct APIProviderSetup<Content: View>: View {
    @ObservedObject var settings: GlobalSettingsStore
    let feature: OptionalFeature
    var configured = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        let enabled = settings.optionalFeatures().isOn(feature)
        let grouped = feature == .otherHTTP
        let notice = enabled ? "Disabling keeps keys and settings." : "Enabling restores saved keys and settings."
        VStack(alignment: .leading) {
            ProviderSwitch(
                title: grouped ? "Other API providers" : feature.name,
                notice: grouped ? ProviderNotice.otherAPI(enabled: enabled) : notice,
                configured: enabled && configured,
                enabled: Binding(
                    get: { settings.optionalFeatures().isOn(feature) },
                    set: { settings.setFeatures([feature: $0]) }
                )
            )
            if enabled {
                content()
            }
        }
    }
}

struct APISettingsView: View {
    @ObservedObject var viewModel: APISettingsViewModel
    var onAPIKeyUpdated: (() -> Void)?
    var revealProvider: ProviderReveal?

    enum KeySection: Hashable {
        case anthropic, openAI, baseURL, gemini, azure, other

        static func otherProvider(_ query: String?) -> AIProviderType? {
            let text = query?.lowercased() ?? ""
            if text.contains("deepseek") {
                return .deepseek
            }
            if text.contains("fireworks") {
                return .fireworks
            }
            if text.contains("grok") || text.contains("xai") {
                return .grok
            }
            if text.contains("groq") {
                return .groq
            }
            if text.contains("z.ai") || text.contains("glm") {
                return .zAI
            }
            if text.contains("ollama") {
                return .ollama
            }
            return nil
        }

        static func matching(_ query: String?) -> Self? {
            guard let query else { return nil }
            let text = query.lowercased()
            if text.contains("azure") {
                return .azure
            }
            if text.contains("base url") {
                return .baseURL
            }
            if text.contains("openai") || text.contains("gpt") || text.contains("service tier") {
                return .openAI
            }
            if text.contains("other api") || otherProvider(text) != nil {
                return .other
            }
            if ["anthropic", "claude", "sonnet", "opus", "haiku"].contains(where: { text.contains($0) }) {
                return .anthropic
            }
            if text.contains("google") || text.contains("gemini") {
                return .gemini
            }
            return nil
        }
    }

    @StateObject private var secureStorageRepairViewModel = SecureStorageRepairViewModel()
    @State private var showSecureStorageRepair = false
    @State private var showAlert = false
    @State private var alertMessage = ""
    @State private var isLoading = false

    @State private var isLoadingAnthropic = false
    @State private var isLoadingOpenAI = false
    @State private var isLoadingOpenAIBaseURL = false
    @State private var isLoadingOllama = false
    @State private var isLoadingGemini = false
    @State private var isLoadingAzure = false
    @State private var isLoadingDeepSeek = false
    @State private var isLoadingFireworks = false
    @State private var isLoadingGrok = false
    @State private var isLoadingGroq = false
    @State private var isLoadingZAI = false

    @State private var showOpenAIAdvanced = false
    @State private var expanded: Set<AIProviderType> = []

    private func disclosure(for provider: AIProviderType) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(provider) },
            set: {
                if $0 {
                    expanded.insert(provider)
                } else {
                    expanded.remove(provider)
                }
            }
        )
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { sections }
                .onChange(of: revealProvider, initial: true) {
                    guard let section = KeySection.matching(revealProvider?.query) else { return }
                    switch section {
                    case .baseURL:
                        expanded.insert(.openAI)
                        showOpenAIAdvanced = true
                    case .anthropic: expanded.insert(.anthropic)
                    case .openAI: expanded.insert(.openAI)
                    case .gemini: expanded.insert(.gemini)
                    case .other:
                        if let provider = KeySection.otherProvider(revealProvider?.query) {
                            expanded.insert(provider)
                        }
                    case .azure: break
                    }
                    proxy.scrollTo(section == .baseURL ? KeySection.openAI : section, anchor: .top)
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showSecureStorageRepair) {
            SecureStorageRepairView(viewModel: secureStorageRepairViewModel) {
                Task {
                    await viewModel.keyManager.forgetAll()
                    await viewModel.loadStoredData()
                    onAPIKeyUpdated?()
                }
            }
        }
        .alert(isPresented: $showAlert) {
            Alert(
                title: Text("API Key Management"),
                message: Text(alertMessage),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    static func apiChargeNotice(for product: MCPFilesystemIdentity.Product) -> String {
        SettingsTab.showsBuiltInChatModelSettings(for: product)
            ? "Oracle and built-in chat can incur API charges separate from your subscription."
            : "Oracle can incur API charges separate from your subscription."
    }

    private var sections: some View {
        VStack(alignment: .leading) {
            Text("API keys").font(.title2.bold())
            Text(Self.apiChargeNotice(for: MCPFilesystemIdentity.current.product))
                .foregroundStyle(.secondary)

            if secureStorageRepairViewModel.isAvailable {
                SecureStorageRepairBanner {
                    showSecureStorageRepair = true
                }
            }

            // Anthropic
            apiKeySection(
                provider: .anthropic,
                title: "Anthropic",
                key: $viewModel.anthropicApiKey,
                saveAction: validateAndSaveAnthropicKey,
                deleteAction: deleteAnthropicKey,
                configured: viewModel.isAnthropicKeyValid,
                isLoading: isLoadingAnthropic,
                infoURL: "https://console.anthropic.com/settings/keys",
                customModel: $viewModel.anthropicCustomModel,
                saveModel: viewModel.saveAnthropicCustomModel
            )
            .id(KeySection.anthropic)

            Divider()

            // OpenAI
            apiKeySection(
                provider: .openAI,
                title: "OpenAI",
                key: $viewModel.openAIApiKey,
                saveAction: validateAndSaveOpenAIKey,
                deleteAction: deleteOpenAIKey,
                configured: viewModel.isOpenAIKeyValid,
                isLoading: isLoadingOpenAI,
                infoURL: "https://platform.openai.com/docs/overview",
                serviceTier: $viewModel.openAIServiceTier,
                onServiceTierChange: { viewModel.saveOpenAIServiceTier() },
                availableModels: viewModel.availableOpenAIModels,
                selectedModel: $viewModel.openAICustomModel,
                saveModel: viewModel.saveOpenAICustomModel
            )
            .id(KeySection.openAI)

            Divider()

            // Gemini
            apiKeySection(
                provider: .gemini,
                title: "Gemini",
                key: $viewModel.geminiApiKey,
                saveAction: validateAndSaveGeminiKey,
                deleteAction: deleteGeminiKey,
                configured: viewModel.isGeminiKeyValid,
                isLoading: isLoadingGemini,
                infoURL: "https://aistudio.google.com",
                customModel: $viewModel.geminiCustomModel,
                saveModel: viewModel.saveGeminiCustomModel
            )
            .id(KeySection.gemini)

            Divider()

            APIProviderSetup(settings: viewModel.featureSettings, feature: .azure, configured: viewModel.isAzureKeyValid) {
                azureSettingsView
            }
            .id(KeySection.azure)

            Divider()

            otherHTTPProviders.id(KeySection.other)
        }
        .padding()
    }

    private var otherHTTPProviders: some View {
        APIProviderSetup(settings: viewModel.featureSettings, feature: .otherHTTP) {
            VStack(alignment: .leading) {
                // DeepSeek
                apiKeySection(
                    provider: .deepseek,
                    title: "DeepSeek",
                    key: $viewModel.deepSeekApiKey,
                    saveAction: validateAndSaveDeepSeekKey,
                    deleteAction: deleteDeepSeekKey,
                    configured: viewModel.isDeepSeekKeyValid,
                    isLoading: isLoadingDeepSeek,
                    infoURL: "https://platform.deepseek.com/api_keys",
                    availableModels: viewModel.availableDeepSeekModels,
                    selectedModel: $viewModel.deepSeekCustomModel,
                    saveModel: viewModel.saveDeepSeekCustomModel
                )

                Divider()

                // Fireworks AI
                apiKeySection(
                    provider: .fireworks,
                    title: "Fireworks AI",
                    key: $viewModel.fireworksApiKey,
                    saveAction: validateAndSaveFireworksKey,
                    deleteAction: deleteFireworksKey,
                    configured: viewModel.isFireworksKeyValid,
                    isLoading: isLoadingFireworks,
                    infoURL: "https://fireworks.ai/settings/users/api-keys",
                    availableModels: viewModel.availableFireworksModels,
                    selectedModel: $viewModel.fireworksCustomModel,
                    saveModel: viewModel.saveFireworksCustomModel
                )

                Divider()

                // Grok (xAI)
                apiKeySection(
                    provider: .grok,
                    title: "Grok (xAI)",
                    key: $viewModel.grokApiKey,
                    saveAction: validateAndSaveGrokKey,
                    deleteAction: deleteGrokKey,
                    configured: viewModel.isGrokKeyValid,
                    isLoading: isLoadingGrok,
                    infoURL: "https://console.x.ai/",
                    caption: ProviderNotice.grok,
                    availableModels: viewModel.availableGrokModels,
                    selectedModel: $viewModel.grokCustomModel,
                    saveModel: viewModel.saveGrokCustomModel
                )

                Divider()

                // Groq
                apiKeySection(
                    provider: .groq,
                    title: "Groq",
                    key: $viewModel.groqApiKey,
                    saveAction: validateAndSaveGroqKey,
                    deleteAction: deleteGroqKey,
                    configured: viewModel.isGroqKeyValid,
                    isLoading: isLoadingGroq,
                    infoURL: "https://console.groq.com/keys",
                    availableModels: viewModel.availableGroqModels,
                    selectedModel: $viewModel.groqCustomModel,
                    saveModel: viewModel.saveGroqCustomModel
                )

                Divider()

                // Z.AI
                apiKeySection(
                    provider: .zAI,
                    title: "Z.ai",
                    key: $viewModel.zaiApiKey,
                    saveAction: validateAndSaveZAIKey,
                    deleteAction: deleteZAIKey,
                    configured: viewModel.isZaiKeyValid,
                    isLoading: isLoadingZAI,
                    infoURL: "https://z.ai/manage-apikey/apikey-list",
                    caption: ProviderNotice.zai,
                    availableModels: viewModel.availableZAIModels,
                    selectedModel: $viewModel.zaiCustomModel,
                    saveModel: viewModel.saveZaiCustomModel
                )

                Divider()

                // Ollama
                ollamaURLView
            }
        }
    }

    private var baseURLSection: some View {
        DisclosureGroup("Custom base URL", isExpanded: $showOpenAIAdvanced) {
            ProviderHTTPConsentView(endpoint: viewModel.openAIConsentURL, consentEndpoint: Binding(
                get: { viewModel.openAIHTTPConsentEndpoint },
                set: { viewModel.setOpenAIHTTPConsent($0) }
            ))
            .disabled(isLoadingOpenAIBaseURL || isLoadingOpenAI)
            keyEntry(
                title: "OpenAI Base URL",
                key: $viewModel.openAIBaseURL,
                saveAction: {
                    let key = viewModel.openAIApiKey
                    isLoadingOpenAIBaseURL = true
                    Task {
                        // A key arriving after a URL-only save would turn it into a model test.
                        guard viewModel.openAIApiKey == key else {
                            isLoadingOpenAIBaseURL = false
                            return
                        }
                        do {
                            let ok = try await viewModel.validateAndSaveOpenAIBaseURL()
                            await MainActor.run {
                                alertMessage = ok ? "OpenAI Base URL saved." : "Could not validate the Base URL."
                                showAlert = true
                                isLoadingOpenAIBaseURL = false
                            }
                        } catch {
                            await MainActor.run {
                                alertMessage = error.asFriendlyString()
                                showAlert = true
                                isLoadingOpenAIBaseURL = false
                            }
                        }
                    }
                },
                deleteAction: {
                    Task {
                        await viewModel.resetOpenAIBaseURL()
                        await MainActor.run {
                            alertMessage = "OpenAI Base URL reset to default."
                            showAlert = true
                        }
                    }
                },
                isURL: true,
                isLoading: isLoadingOpenAIBaseURL,
                infoURL: "https://platform.openai.com/docs/api-reference/introduction",
                caption: "Defaults to https://api.openai.com/v1. Include any proxy path. Save the URL before saving a new key. Testing sends the key to this address."
            )
        }
    }

    private func openURL(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    private func azureCustomModelPicker() -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Add Custom Deployment").font(.subheadline)
            if viewModel.availableAzureModels.isEmpty {
                Text("No deployments found. Use Test & Save to refresh.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                HStack(spacing: 8) {
                    Picker("", selection: $viewModel.azureCustomModel) {
                        Text("None (Remove custom deployment)").tag("")
                        Divider()
                        ForEach(viewModel.availableAzureModels, id: \.id) { descriptor in
                            Text(descriptor.displayName).tag(descriptor.id)
                        }
                    }
                    .pickerStyle(MenuPickerStyle())
                    .labelsHidden()
                    .onChange(of: viewModel.azureCustomModel) { _, _ in
                        viewModel.saveAzureCustomModel()
                    }

                    if !viewModel.azureCustomModel.isEmpty {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    }
                    Spacer()
                }

                if viewModel.azureCustomModel.isEmpty {
                    Text("Will use highest priority deployment discovered.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if let descriptor = viewModel.availableAzureModels.first(where: { $0.id == viewModel.azureCustomModel }) {
                    Text("'\(descriptor.displayName)' added to priority list.")
                        .font(.caption)
                        .foregroundColor(.green)
                } else {
                    Text("'\(viewModel.azureCustomModel)' added to priority list.")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }
        }
    }

    private func apiKeySection(
        provider: AIProviderType,
        title: String,
        key: Binding<String>,
        saveAction: @escaping () -> Void,
        deleteAction: @escaping () -> Void,
        configured: Bool,
        isLoading: Bool,
        infoURL: String,
        caption: String? = nil,
        serviceTier: Binding<String>? = nil,
        onServiceTierChange: (() -> Void)? = nil,
        customModel: Binding<String>? = nil,
        availableModels: [String] = [],
        selectedModel: Binding<String>? = nil,
        saveModel: @escaping () -> Void
    ) -> some View {
        let empty = key.wrappedValue.isEmpty
        let status: String = if isLoading {
            "Testing…"
        } else if configured {
            "Configured"
        } else if empty {
            viewModel.keychainAccessDiagnostics.last { $0.provider == provider }?.reason.displayMessage ?? "No key entered"
        } else {
            "Key entered"
        }
        return ProviderRow(
            title: title,
            status: status,
            disclosure: empty && !configured ? "Add Key" : "Manage",
            infoURL: infoURL,
            expanded: disclosure(for: provider)
        ) {
            if provider == .openAI {
                if !viewModel.openAIBaseURL.isEmpty {
                    Text("Custom endpoint: \(viewModel.openAIBaseURL). Save address changes before testing the key.")
                }
                baseURLSection
            }
            keyEntry(
                title: title,
                key: key,
                saveAction: saveAction,
                deleteAction: deleteAction,
                isLoading: isLoading,
                caption: caption
            )

            // Service Tier (for OpenAI Responses API)
            if let serviceTier {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Auto uses project settings. Flex costs less; Priority is faster. A model’s tier overrides this setting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Text("Service Tier")
                            .font(.subheadline)
                            .foregroundColor(.primary)
                        Picker("", selection: serviceTier) {
                            Text("Auto").tag("auto")
                            Text("Default").tag("default")
                            Text("Flex").tag("flex")
                            Text("Priority").tag("priority")
                        }
                        .pickerStyle(MenuPickerStyle())
                        .labelsHidden()
                        .frame(width: 100)
                        .onChange(of: serviceTier.wrappedValue) { _, _ in
                            onServiceTierChange?()
                        }
                        Spacer()
                    }

                    Toggle("Show service-tier variants in model list", isOn: $viewModel.openAIShowServiceTierVariants)
                        .toggleStyle(.switch)
                        .onChange(of: viewModel.openAIShowServiceTierVariants) { _, _ in
                            viewModel.saveOpenAIShowServiceTierVariants()
                            onAPIKeyUpdated?()
                        }
                }
            }

            if let selectedModel {
                if availableModels.isEmpty {
                    Text("Test and save your API key to fetch models.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Add Custom Model").font(.subheadline)
                        HStack {
                            Picker("", selection: selectedModel) {
                                // Add "None" option with empty string
                                Text("None (Remove custom model)").tag("")
                                Divider()

                                ForEach(availableModels, id: \.self) { model in
                                    Text(model).tag(model)
                                }
                            }
                            .pickerStyle(MenuPickerStyle())
                            .labelsHidden()
                            .onChange(of: selectedModel.wrappedValue) { _, _ in
                                saveModel()
                            }

                            if !selectedModel.wrappedValue.isEmpty {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                            }
                            Spacer()
                        }
                        if !selectedModel.wrappedValue.isEmpty {
                            Text("Model '\(selectedModel.wrappedValue)' added to model list")
                                .font(.caption)
                                .foregroundColor(.green)
                        }
                    }
                }
            } else if let customModel {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Custom Model").font(.subheadline)
                    HStack {
                        TextField("Enter model name", text: customModel)
                            .textFieldStyle(RoundedBorderTextFieldStyle())

                        Button("Save", action: saveModel)
                            .disabled(customModel.wrappedValue.isEmpty)

                        Button(action: {
                            // Clear the custom model field and persist the change
                            customModel.wrappedValue = ""
                            saveModel()
                        }) {
                            Image(systemName: "trash")
                                .frame(width: 16, height: 16)
                        }
                        .disabled(customModel.wrappedValue.isEmpty)
                        .accessibilityLabel("Remove custom model")
                    }
                }
            }
        }
    }

    private func keyEntry(
        title: String,
        key: Binding<String>,
        saveAction: @escaping () -> Void,
        deleteAction: @escaping () -> Void,
        isURL: Bool = false,
        isLoading: Bool,
        infoURL: String? = nil,
        caption: String? = nil
    ) -> some View {
        VStack(alignment: .leading) {
            if let infoURL, let url = URL(string: infoURL) {
                Link("API reference ↗", destination: url)
            }
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            HStack {
                if isURL {
                    TextField("Enter URL", text: key)
                        .accessibilityLabel(title)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                } else {
                    SecureField("Enter key", text: key)
                        .accessibilityLabel(title)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                }
                if isLoading {
                    ProgressView()
                        .scaleEffect(0.8)
                        .frame(height: 20)
                } else if isURL, viewModel.isOpenAIBaseURLValid {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                }
            }

            HStack(spacing: 10) {
                Group {
                    if isURL, viewModel.openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(action: {
                            guard viewModel.openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                            saveAction()
                        }) { Text("Save URL").frame(maxWidth: .infinity) }
                    } else {
                        ProviderTestButton(provider: title, savesSettings: true, action: saveAction)
                    }
                }
                .disabled(key.wrappedValue.isEmpty || isLoading)
                .buttonStyle(.bordered)

                Button(action: deleteAction) {
                    Text(isURL ? "Reset to Default" : "Delete")
                        .frame(maxWidth: .infinity)
                }
                .disabled(
                    (isURL && key.wrappedValue == "http://localhost:11434") ||
                        (!isURL && key.wrappedValue.isEmpty) ||
                        isLoading
                )
                .buttonStyle(.bordered)
            }
        }
    }

    private var azureSettingsView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Only use a trusted endpoint. It receives your API key.")
                Button(action: {
                    openURL("https://portal.azure.com/")
                }) {
                    Image(systemName: "info.circle")
                        .foregroundColor(.blue)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("Open Azure portal")
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Base URL")
                        .frame(width: 120, alignment: .leading)
                    TextField("https://example.openai.azure.com", text: $viewModel.azureBaseURL)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                }
                ProviderHTTPConsentView(endpoint: viewModel.azureConsentURL, consentEndpoint: Binding(
                    get: { viewModel.azureHTTPConsentEndpoint },
                    set: { endpoint in
                        Task {
                            isLoadingAzure = true
                            defer { isLoadingAzure = false }
                            do { try await viewModel.setAzureHTTPConsent(endpoint) }
                            catch {
                                alertMessage = "Could not update HTTP consent: \(error.localizedDescription)"
                                showAlert = true
                            }
                        }
                    }
                ))
                .disabled(isLoadingAzure)

                HStack {
                    Text("API Version")
                        .frame(width: 120, alignment: .leading)
                    TextField("API Version", text: $viewModel.azureApiVersion)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                }

                HStack {
                    Text("API Key")
                        .frame(width: 120, alignment: .leading)
                    SecureField("Azure API Key", text: $viewModel.azureApiKey)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                }
            }

            if isLoadingAzure {
                ProgressView()
                    .scaleEffect(0.8)
            }

            if viewModel.isAzureKeyValid {
                azureCustomModelPicker()
            }

            HStack(spacing: 10) {
                ProviderTestButton(provider: "Azure OpenAI", savesSettings: true, action: validateAndSaveAzureKey)
                    .disabled(
                        viewModel.azureBaseURL.isEmpty
                            || viewModel.azureApiKey.isEmpty
                            || viewModel.azureApiVersion.isEmpty
                            || isLoadingAzure
                    )
                    .buttonStyle(.bordered)

                Button(action: deleteAzureKey) {
                    Text("Delete")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!viewModel.isAzureKeyValid || isLoadingAzure)
                .buttonStyle(.bordered)
            }
        }
    }

    private var ollamaURLView: some View {
        ProviderRow(
            title: "Ollama / LM Studio",
            status: isLoadingOllama ? "Checking…" : viewModel.isOllamaURLValid && viewModel.isOllamaModelValid ? "Configured" : "Set up a model",
            infoURL: "https://ollama.com/download",
            expanded: disclosure(for: .ollama)
        ) {
            Text("Ollama uses port 11434. LM Studio uses port 1234.")
            VStack(alignment: .leading, spacing: 4) {
                Text("URL").font(.subheadline)
                HStack {
                    TextField("Enter URL", text: $viewModel.ollamaURL)
                        .textFieldStyle(RoundedBorderTextFieldStyle())

                    if isLoadingOllama {
                        ProgressView()
                            .scaleEffect(0.8)
                            .frame(height: 20)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Model").font(.subheadline)
                if viewModel.availableLocalModels.isEmpty {
                    Text("Validate the URL to fetch models.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    HStack {
                        Picker("", selection: $viewModel.ollamaModel) {
                            ForEach(viewModel.availableLocalModels, id: \.self) { model in
                                Text(model).tag(model)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .labelsHidden()
                        .onChange(of: viewModel.ollamaModel) { _, _ in
                            Task {
                                await viewModel.updateAvailableModels()
                            }
                        }

                        if viewModel.isOllamaModelValid {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                        }
                        Spacer()
                    }
                }
            }

            HStack(spacing: 10) {
                Button(action: validateAndSaveOllamaSettings) {
                    Text(viewModel.isOllamaModelValid ? "Refresh models" : "Validate & fetch models")
                        .frame(maxWidth: .infinity)
                }
                .disabled(
                    viewModel.ollamaURL.isEmpty ||
                        isLoadingOllama
                )
                .buttonStyle(.bordered)

                Button(action: resetOllamaSettings) {
                    Text("Reset to Default")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func validateAndSaveOllamaSettings() {
        let address = viewModel.ollamaURL
        isLoadingOllama = true
        Task {
            do {
                let isURLValid = try await viewModel.validateOllamaURL()
                if isURLValid {
                    let isSaved = try await viewModel.validateAndSaveKey(
                        key: address,
                        for: .ollama
                    ) {
                        true
                    }
                    if isSaved {
                        viewModel.updateOllamaModel(viewModel.ollamaModel)
                        await MainActor.run {
                            alertMessage = "Ollama settings and model saved successfully"
                            showAlert = true
                        }
                    } else {
                        await MainActor.run {
                            alertMessage = "Failed to save Ollama URL. Please try again."
                            showAlert = true
                        }
                    }
                } else {
                    await MainActor.run {
                        alertMessage = "Invalid Ollama URL. Please check and try again."
                        showAlert = true
                    }
                }
            } catch {
                await MainActor.run {
                    alertMessage = "Error validating Ollama settings: \(error.asFriendlyString())"
                    showAlert = true
                }
            }
            await MainActor.run {
                isLoadingOllama = false
            }
        }
    }

    private func resetOllamaSettings() {
        viewModel.ollamaURL = "http://localhost:11434"
        viewModel.ollamaModel = ""
        viewModel.availableLocalModels = []
        UserDefaults.standard.set([], forKey: "OllamaLocalModels")
        Task {
            await viewModel.updateAvailableModels()
        }
    }

    private func validateAndSaveAnthropicKey() {
        isLoadingAnthropic = true
        validateAndSaveKey(key: viewModel.anthropicApiKey, for: .anthropic) {
            try await viewModel.validateAnthropicKey()
        }
    }

    private func validateAndSaveOpenAIKey() {
        isLoadingOpenAI = true
        validateAndSaveKey(key: viewModel.openAIApiKey, for: .openAI) {
            try await viewModel.validateOpenAIKey()
        }
    }

    private func validateAndSaveGeminiKey() {
        isLoadingGemini = true
        validateAndSaveKey(key: viewModel.geminiApiKey, for: .gemini) {
            try await viewModel.validateGeminiKey()
        }
    }

    private func validateAndSaveDeepSeekKey() {
        isLoadingDeepSeek = true
        validateAndSaveKey(key: viewModel.deepSeekApiKey, for: .deepseek) {
            try await viewModel.validateDeepSeekKey()
        }
    }

    private func validateAndSaveFireworksKey() {
        isLoadingFireworks = true
        validateAndSaveKey(key: viewModel.fireworksApiKey, for: .fireworks) {
            try await viewModel.validateFireworksKey()
        }
    }

    private func validateAndSaveGrokKey() {
        isLoadingGrok = true
        validateAndSaveKey(key: viewModel.grokApiKey, for: .grok) {
            try await viewModel.validateGrokKey()
        }
    }

    private func validateAndSaveKey(
        key: String,
        for providerType: AIProviderType,
        validationFunc: @escaping () async throws -> Bool
    ) {
        Task {
            do {
                let isValid = try await viewModel.validateAndSaveKey(
                    key: key,
                    for: providerType,
                    validationFunc: validationFunc
                )
                await MainActor.run {
                    if isValid {
                        onAPIKeyUpdated?()
                    } else {
                        alertMessage = "Unable to validate API Key. Please check that your key is correct and that you have funds available in your account."
                        showAlert = true
                    }
                    isLoadingAnthropic = false
                    isLoadingOpenAI = false
                    isLoadingGemini = false
                    isLoadingDeepSeek = false
                    isLoadingFireworks = false
                    isLoadingGrok = false
                    isLoadingGroq = false
                    isLoadingZAI = false
                }
            } catch {
                await MainActor.run {
                    alertMessage = "Error validating API Key: \(error.asFriendlyString())"
                    showAlert = true
                    isLoadingAnthropic = false
                    isLoadingOpenAI = false
                    isLoadingGemini = false
                    isLoadingDeepSeek = false
                    isLoadingFireworks = false
                    isLoadingGrok = false
                    isLoadingGroq = false
                }
                isLoadingZAI = false
            }
        }
    }

    private func deleteAnthropicKey() {
        deleteKey(for: .anthropic)
    }

    private func deleteOpenAIKey() {
        deleteKey(for: .openAI)
    }

    private func deleteGeminiKey() {
        deleteKey(for: .gemini)
    }

    private func deleteDeepSeekKey() {
        deleteKey(for: .deepseek)
    }

    private func deleteFireworksKey() {
        deleteKey(for: .fireworks)
    }

    private func deleteGrokKey() {
        deleteKey(for: .grok)
    }

    private func validateAndSaveGroqKey() {
        isLoadingGroq = true
        validateAndSaveKey(key: viewModel.groqApiKey, for: .groq) {
            try await viewModel.validateGroqKey()
        }
    }

    private func deleteGroqKey() {
        deleteKey(for: .groq)
    }

    private func validateAndSaveZAIKey() {
        isLoadingZAI = true
        validateAndSaveKey(key: viewModel.zaiApiKey, for: .zAI) {
            try await viewModel.validateZAIKey()
        }
    }

    private func deleteZAIKey() {
        deleteKey(for: .zAI)
    }

    private func validateAndSaveAzureKey() {
        isLoadingAzure = true
        Task {
            do {
                let success = try await viewModel.validateAzureSettings()
                await MainActor.run {
                    isLoadingAzure = false
                    alertMessage = success ? "Azure settings validated and saved!" : "Failed to validate Azure settings."
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                await MainActor.run {
                    isLoadingAzure = false
                    alertMessage = "Error validating Azure settings: \(error.asFriendlyString())"
                    showAlert = true
                }
            }
        }
    }

    private func deleteAzureKey() {
        isLoadingAzure = true
        Task {
            do {
                try await viewModel.deleteAzureKey()
                await MainActor.run {
                    isLoadingAzure = false
                    alertMessage = "Azure configuration removed."
                    showAlert = true
                    onAPIKeyUpdated?()
                }
            } catch {
                await MainActor.run {
                    isLoadingAzure = false
                    alertMessage = "Error deleting Azure key: \(error.asFriendlyString())"
                    showAlert = true
                }
            }
        }
    }

    private func deleteKey(for providerType: AIProviderType) {
        isLoading = true
        Task {
            do {
                try await viewModel.deleteKey(for: providerType)
                await MainActor.run {
                    alertMessage = "Key deleted successfully"
                    onAPIKeyUpdated?()
                    showAlert = true
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    alertMessage = "Error deleting key: \(error.asFriendlyString())"
                    showAlert = true
                    isLoading = false
                }
            }
        }
    }
}
