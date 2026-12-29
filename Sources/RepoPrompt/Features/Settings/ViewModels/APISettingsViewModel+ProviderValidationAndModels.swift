import Combine
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptHTTPProviders
import RepoPromptProcess
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import SwiftUI

extension APISettingsViewModel {
    /// A second validation of the same key supersedes the first. Observe disconnects
    /// synchronously, even if the provider is back on before the request resumes.
    func validationCheck(
        _ feature: OptionalFeature?, for provider: AIProviderType? = nil,
        inputs: @escaping @MainActor () -> [String?]
    ) -> @MainActor () -> Bool {
        guard isOn(feature), !Task.isCancelled, !windowCloseRequested else { return { false } }
        let original = inputs()
        let id = UUID()
        if let provider { latestKeyValidation[provider] = id }
        var enabled = true
        let observation = featureSettings.optionalFeatureChanges.sink { snapshot in
            if let feature, !snapshot.isOn(feature) { enabled = false }
        }
        return { [self] in
            withExtendedLifetime(observation) {
                enabled && !Task.isCancelled && !windowCloseRequested && !hasPreparedForWindowClose
                    && (provider.map { self.latestKeyValidation[$0] == id } ?? true) && inputs() == original
            }
        }
    }

    func validateAnthropicKey() async throws -> Bool {
        let trimmedKey = anthropicApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isValid = try await aiQueriesService.testAnthropicAPI(with: trimmedKey)
        if isValid {
            try await keyManager.saveAPIKey(trimmedKey, for: .anthropic)
        }
        isAnthropicKeyValid = isValid
        return isValid
    }

    func validateOpenAIKey() async throws -> Bool {
        let trimmed = openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        // Use override if present; malformed overrides must not fall back to another endpoint.
        if !openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           OpenAIURLHelper.normalizeBaseURL(openAIBaseURL) == nil
        {
            throw ProviderEndpointConsent.ValidationError.invalidEndpoint
        }
        let (base, version) = normalizedOpenAIBaseURLAndVersion(openAIBaseURL)
        /// Only the key is saved here, and chats send it to the saved address. The field shows no saved version.
        func requireSavedAddress() throws {
            let saved = normalizedOpenAIBaseURLAndVersion(UserDefaults.standard.string(forKey: "customBaseURLOpenAI"))
            let savedVersion = UserDefaults.standard.string(forKey: "customOpenAIVersionOverride") ?? saved.1 ?? "v1"
            guard base == saved.0, version == nil || version == savedVersion else {
                throw AIProviderError.invalidConfiguration(detail: "Save the new Base URL first, then the key.")
            }
        }
        try requireSavedAddress()
        let ok = try await aiQueriesService.testOpenAIAPI(
            with: trimmed,
            baseURL: base.isEmpty ? nil : base,
            httpCredentialConsentEndpoint: openAIHTTPConsentEndpoint
        )
        if ok {
            // Another window can save a different address during the test.
            try requireSavedAddress()
            try await keyManager.saveAPIKey(trimmed, for: .openAI)
            openAIApiKey = trimmed
            isOpenAIKeyValid = true
            await updateOpenAIModels()
        } else { isOpenAIKeyValid = false }
        return ok
    }

    // SEARCH-HELPER: OpenAI Base URL, Validate Base URL, Custom Endpoint
    func validateAndSaveOpenAIBaseURL() async throws -> Bool {
        // Parse base and optional version from the user input
        if !openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           OpenAIURLHelper.normalizeBaseURL(openAIBaseURL) == nil
        {
            throw ProviderEndpointConsent.ValidationError.invalidEndpoint
        }
        let (baseURLString, version) = normalizedOpenAIBaseURLAndVersion(openAIBaseURL)

        // If no key is present, persist base/version but mark as not validated (old behavior preserved)
        guard !openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            UserDefaults.standard.set(baseURLString, forKey: "customBaseURLOpenAI")
            if let v = version, !v.isEmpty {
                UserDefaults.standard.set(v, forKey: "customOpenAIVersionOverride")
            } else {
                UserDefaults.standard.removeObject(forKey: "customOpenAIVersionOverride")
            }
            openAIBaseURL = baseURLString
            UserDefaults.standard.set(openAIHTTPConsentEndpoint, forKey: "openAIHTTPConsentEndpoint")
            isOpenAIBaseURLValid = false
            return true
        }

        // Validate using a temporary override that *includes* the version to ensure the probe hits the correct endpoint
        let baseForTest = version.map { "\(baseURLString)/\($0)" } ?? baseURLString
        let consentEndpoint = openAIHTTPConsentEndpoint
        let ok = try await aiQueriesService.testOpenAIAPI(with: openAIApiKey, baseURL: baseForTest, httpCredentialConsentEndpoint: consentEndpoint)
        if ok {
            UserDefaults.standard.set(baseURLString, forKey: "customBaseURLOpenAI")
            if let v = version, !v.isEmpty {
                UserDefaults.standard.set(v, forKey: "customOpenAIVersionOverride")
            } else {
                UserDefaults.standard.removeObject(forKey: "customOpenAIVersionOverride")
            }
            openAIBaseURL = baseURLString
            openAIHTTPConsentEndpoint = consentEndpoint
            UserDefaults.standard.set(consentEndpoint, forKey: "openAIHTTPConsentEndpoint")
            isOpenAIBaseURLValid = true
            await updateOpenAIModels()
        } else {
            isOpenAIBaseURLValid = false
        }
        return ok
    }

    // SEARCH-HELPER: Reset OpenAI Base URL, Clear Custom Endpoint
    func resetOpenAIBaseURL() async {
        UserDefaults.standard.removeObject(forKey: "customBaseURLOpenAI")
        UserDefaults.standard.removeObject(forKey: "customOpenAIVersionOverride")
        UserDefaults.standard.removeObject(forKey: "openAIHTTPConsentEndpoint")
        openAIHTTPConsentEndpoint = nil
        openAIBaseURL = ""
        isOpenAIBaseURLValid = false
        await updateOpenAIModels()
    }

    func validateOllamaURL() async throws -> Bool {
        let current = validationCheck(.otherHTTP, for: .ollama) { [self] in [ollamaURL] }
        guard current() else { return false }
        let baseURL = ollamaURL.hasSuffix("/v1") ? ollamaURL : (ollamaURL.hasSuffix("/") ? ollamaURL + "v1" : ollamaURL + "/v1")

        let provider = CustomOpenAIProvider(
            host: CustomOpenAIAppHost(), baseURL: baseURL,
            apiKey: "",
            defaultModel: "llama2",
            defaultTemperature: 0.7,
            customHeaders: [:]
        )

        do {
            let models = try await provider.getAvailableModels()
            guard current() else { return false }
            availableLocalModels = models
            UserDefaults.standard.set(models, forKey: "OllamaLocalModels")
            ollamaModel = models.first ?? ""
            isOllamaURLValid = true
            validateOllamaModel()
            return true
        } catch {
            guard current() else { throw error }
            isOllamaURLValid = false
            isOllamaModelValid = false
            availableLocalModels = []
            UserDefaults.standard.removeObject(forKey: "OllamaLocalModels")
            throw error
        }
    }

    func validateOllamaModel() {
        let isValid = !ollamaModel.isEmpty && availableLocalModels.contains(ollamaModel)
        isOllamaModelValid = isValid

        if !isValid {
            ollamaModel = ""
            isOllamaModelValid = false
        }

        UserDefaults.standard.set(ollamaModel, forKey: "ollamaModel")

        Task {
            await updateAvailableModels()
        }
    }

    func addCustomOpenRouterModel(_ inputName: String) {
        Task {
            let prefix = "openrouter_custom_"
            let normalizedName = inputName.hasPrefix(prefix) ? inputName : (prefix + inputName)
            if !customOpenRouterModels.contains(normalizedName) {
                do {
                    let rawModelName = String(normalizedName.dropFirst(prefix.count))
                    let isValid = try await aiQueriesService.testOpenRouterAPI(
                        with: openRouterApiKey,
                        model: .openrouterCustom(name: rawModelName)
                    )
                    if isValid {
                        customOpenRouterModels.append(normalizedName)
                        validOpenRouterModels.insert(rawModelName)
                        UserDefaults.standard.set(customOpenRouterModels, forKey: "CustomOpenRouterModels")
                    } else {
                        print("The custom model \(normalizedName) is invalid.")
                    }
                    self.isAddingCustomModel = false
                    await updateAvailableModels()
                } catch {
                    print("Error testing OpenRouter model: \(error)")
                    self.isAddingCustomModel = false
                    self.lastErrorMessage = "Failed to add model: \(error.localizedDescription)"
                }
            }
        }
    }

    func removeCustomOpenRouterModel(at index: Int) {
        let modelName = customOpenRouterModels[index]
        customOpenRouterModels.remove(at: index)
        validOpenRouterModels.remove(modelName)
        UserDefaults.standard.set(customOpenRouterModels, forKey: "CustomOpenRouterModels")
        Task {
            await updateAvailableModels()
        }
    }

    func testOpenRouterModel(_ modelName: String) {
        Task {
            do {
                let isValid = try await aiQueriesService.testOpenRouterAPI(with: openRouterApiKey, model: .openrouterCustom(name: modelName))
                if isValid {
                    validOpenRouterModels.insert(modelName)
                } else {
                    validOpenRouterModels.remove(modelName)
                }
                await updateAvailableModels()
            } catch {
                print("Error testing OpenRouter model: \(error)")
                validOpenRouterModels.remove(modelName)
                await updateAvailableModels()
            }
        }
    }

    func validateOpenRouterKey() async throws -> Bool {
        let current = validationCheck(.openRouter, for: .openRouter) { [self] in [openRouterApiKey] }
        guard current() else { return false }
        let trimmedKey = openRouterApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            isOpenRouterKeyValid = false
            throw NSError(domain: "OpenRouterValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "OpenRouter API key cannot be empty."
            ])
        }

        await fetchOpenRouterModels(ifCurrent: current)
        guard current() else { return false }
        isOpenRouterKeyValid = false
        guard !fetchedOpenRouterModels.isEmpty else { return false }
        try await keyManager.saveAPIKey(trimmedKey, for: .openRouter)
        guard current() else { return false }
        isOpenRouterKeyValid = true
        return true
    }

    /// Method to update OpenRouter configuration
    func updateOpenRouterConfig(maxTokens: Int? = nil, useCustomSettings: Bool? = nil) {
        var config = openRouterConfig

        if let maxTokens {
            config.baseConfig.maxTokens = maxTokens
        }

        if let useCustomSettings {
            config.useCustomSettings = useCustomSettings
        }

        openRouterConfig = config
    }

    /// Methods for custom headers
    func setOpenRouterHeader(key: String, value: String) {
        var config = openRouterConfig
        config.customHeaders[key] = value
        openRouterConfig = config
    }

    func removeOpenRouterHeader(key: String) {
        var config = openRouterConfig
        config.customHeaders.removeValue(forKey: key)
        openRouterConfig = config
    }

    func validateGeminiKey() async throws -> Bool {
        let trimmed = geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = try await aiQueriesService.testGeminiAPI(with: trimmed)
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .gemini)
            geminiApiKey = trimmed
            isGeminiKeyValid = true
        } else { isGeminiKeyValid = false }
        return ok
    }

    /// NEW:
    func validateDeepSeekKey() async throws -> Bool {
        let trimmed = deepSeekApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = validationCheck(.otherHTTP, for: .deepseek) { [self] in [deepSeekApiKey] }
        guard current() else { return false }
        let ok = try await aiQueriesService.testDeepSeekAPI(with: trimmed)
        guard current() else { return false }
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .deepseek)
            guard current() else { return false }
            deepSeekApiKey = trimmed
            isDeepSeekKeyValid = true
            await updateDeepSeekModels()
        } else { isDeepSeekKeyValid = false }
        return ok
    }

    /// NEW: Fireworks
    func validateFireworksKey() async throws -> Bool {
        let trimmed = fireworksApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = validationCheck(.otherHTTP, for: .fireworks) { [self] in [fireworksApiKey] }
        guard current() else { return false }
        let ok = try await aiQueriesService.testFireworksAPI(with: trimmed)
        guard current() else { return false }
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .fireworks)
            guard current() else { return false }
            fireworksApiKey = trimmed
            isFireworksKeyValid = true
            await updateFireworksModels()
        } else { isFireworksKeyValid = false }
        return ok
    }

    func validateGrokKey() async throws -> Bool {
        let trimmed = grokApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = validationCheck(.otherHTTP, for: .grok) { [self] in [grokApiKey] }
        guard current() else { return false }
        let ok = try await aiQueriesService.testGrokAPI(with: trimmed)
        guard current() else { return false }
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .grok)
            guard current() else { return false }
            grokApiKey = trimmed
            isGrokKeyValid = true
            await updateGrokModels()
        } else { isGrokKeyValid = false }
        return ok
    }

    func validateGroqKey() async throws -> Bool {
        let trimmed = groqApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = validationCheck(.otherHTTP, for: .groq) { [self] in [groqApiKey] }
        guard current() else { return false }
        let ok = try await aiQueriesService.testGroqAPI(with: trimmed)
        guard current() else { return false }
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .groq)
            guard current() else { return false }
            groqApiKey = trimmed
            isGroqKeyValid = true
            await updateGroqModels()
        } else { isGroqKeyValid = false }
        return ok
    }

    func validateZAIKey() async throws -> Bool {
        let trimmed = zaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = validationCheck(.otherHTTP, for: .zAI) { [self] in [zaiApiKey] }
        guard current() else { return false }
        let ok = try await aiQueriesService.testZAIAPI(with: trimmed)
        guard current() else { return false }
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .zAI)
            guard current() else { return false }
            invalidateCompatibleBackendTestResult(for: .glmZAI)
            publish(.found(trimmed), for: .zAI)
            await updateAvailableModels()
        } else {
            isZaiKeyValid = false
            availableZAIModels = []
        }
        return ok
    }

    func validateZAICodingPlanKey() async throws -> Bool {
        let trimmed = zaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = validationCheck(.glmZAI, for: .zAI) { [self] in [zaiApiKey] }
        guard current() else { return false }
        let ok: Bool
        do {
            ok = try await aiQueriesService.testZAICodingPlanAPI(with: trimmed, settings: featureSettings) {
                await current()
            }
        } catch {
            guard current() else { return false }
            await markZAIValidationUnavailable()
            throw error
        }
        guard current() else { return false }
        if ok {
            try await keyManager.saveAPIKey(trimmed, for: .zAI)
            guard current() else { return false }
            invalidateCompatibleBackendTestResult(for: .glmZAI)
            publish(.found(trimmed), for: .zAI)
            await updateAvailableModels()
        } else {
            await markZAIValidationUnavailable()
        }
        return ok
    }

    /// The stored key is unchanged, so GLM keeps its state.
    func markZAIValidationUnavailable() async {
        isZaiKeyValid = false
        availableZAIModels = []
        await updateAvailableModels()
    }

    func setOpenAIHTTPConsent(_ endpoint: String?) {
        UserDefaults.standard.set(endpoint, forKey: "openAIHTTPConsentEndpoint")
        openAIHTTPConsentEndpoint = endpoint
    }

    func setCustomProviderHTTPConsent(_ endpoint: String?) async throws {
        if endpoint == nil { try await CustomProviderConfiguration.revokeHTTPConsent(keyManager: keyManager) }
        customProviderHTTPConsentEndpoint = endpoint
    }

    func setAzureHTTPConsent(_ endpoint: String?) async throws {
        if endpoint == nil, let stored = try await keyManager.getAPIKey(for: .azure), !stored.isEmpty {
            guard let data = stored.data(using: .utf8) else { throw AIProviderError.providerNotConfigured }
            let config = try JSONDecoder().decode(AzureOpenAIConfiguration.self, from: data).revokingHTTPConsent()
            let encoded = try JSONEncoder().encode(config)
            guard let json = String(data: encoded, encoding: .utf8) else { throw AIProviderError.providerNotConfigured }
            try await keyManager.saveAPIKey(json, for: .azure)
        }
        azureHTTPConsentEndpoint = endpoint
    }

    var customProviderConsentURL: String {
        OpenAIURLHelper.normalizeBaseURLString(customProviderURL) ?? customProviderURL
    }

    var openAIConsentURL: String {
        OpenAIURLHelper.normalizeBaseURLString(openAIBaseURL) ?? openAIBaseURL
    }

    var azureConsentURL: String {
        normalizeAzureBaseURL(from: azureBaseURL)?.absoluteString ?? azureBaseURL
    }

    // MARK: - Custom Provider (OpenAI-compatible)

    func validateCustomProvider(httpClient: any RepoPromptFoundation.HTTPClient = DefaultHTTPClient.aiClient) async throws -> Bool {
        let current = validationCheck(.customEndpoint, for: .customProvider) { [self] in
            [
                customProviderURL,
                customProviderApiKey,
                customProviderHTTPConsentEndpoint,
                customProviderUserModel,
                customProviderMaxTokensString,
                String(customProviderIncludeContentType)
            ]
        }
        guard current() else { return false }
        // 0️⃣ Basic validation --------------------------------------------------
        let trimmedURL = customProviderURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            throw CustomProviderValidationError.networkError(
                NSError(domain: "CustomProvider", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Base URL is required. Please enter your provider's API endpoint."
                ])
            )
        }

        // Parse base + optional version
        let split = OpenAIURLHelper.splitBaseURLAndVersion(trimmedURL)
        guard let baseURL = split.base?.absoluteString, !baseURL.isEmpty else {
            throw CustomProviderValidationError.networkError(
                NSError(domain: "CustomProvider", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Invalid URL format: '\(trimmedURL)'. Please check the URL and try again."
                ])
            )
        }
        let detectedVersion = split.version

        // ─── Fetch current config (if any) so we can retain the user's model list
        let existingConfig = try? CustomProviderConfiguration.load()
        let previouslyEnabled = existingConfig?.enabledModels ?? []

        let apiKey = customProviderApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let consentEndpoint = customProviderHTTPConsentEndpoint
        try ProviderEndpointConsent.validate(baseURL, credentialBearing: !apiKey.isEmpty, consentEndpoint: consentEndpoint)
        let userModel = customProviderUserModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxTokensValue = Int(customProviderMaxTokensString)

        // 1️⃣ Validate endpoint: either test custom model OR fetch model list
        var fetchedModels: [String] = []

        if !userModel.isEmpty {
            // User specified a model → validate it with a test completion (skip model list fetch)
            let testProvider = OpenAIProvider(
                host: OpenAIProviderAppHost(),
                apiKey: apiKey,
                baseURL: URL(string: baseURL),
                configuredMaxTokens: 16,
                overrideVersion: detectedVersion,
                includeUsageInStream: false,
                httpCredentialConsentEndpoint: consentEndpoint
            )

            let testMessage = AIMessage(
                systemPrompt: "You are a helpful assistant.",
                userMessage: "Say hello"
            )

            do {
                let result = try await testProvider.completeMessage(
                    testMessage,
                    model: .customProviderUser(name: userModel),
                    maxTokens: 10
                )
                guard result.text.lowercased().contains("hello") else {
                    throw CustomProviderValidationError.modelTestFailed(model: userModel)
                }
            } catch let error as CustomProviderValidationError {
                throw error
            } catch {
                throw CustomProviderValidationError.modelTestFailed(model: userModel, underlyingError: error)
            }
        } else {
            // No custom model → fetch available models to validate endpoint
            let probeProvider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: baseURL,
                apiKey: apiKey,
                defaultModel: "gpt-4o",
                defaultTemperature: 0.7,
                apiVersion: detectedVersion,
                httpCredentialConsentEndpoint: consentEndpoint, httpClient: httpClient
            )

            do {
                fetchedModels = try await probeProvider.getAvailableModels()
                guard !fetchedModels.isEmpty else {
                    throw CustomProviderValidationError.noModelsAvailable(endpoint: "\(baseURL)\(detectedVersion.map { "/\($0)" } ?? "")/models")
                }
            } catch let error as CustomOpenAIProviderError {
                throw CustomProviderValidationError.endpointError(endpoint: "\(baseURL)\(detectedVersion.map { "/\($0)" } ?? "")/models", error: error)
            } catch let error as CustomProviderValidationError {
                throw error
            } catch {
                throw CustomProviderValidationError.networkError(error)
            }
        }

        guard current() else { return false }

        // 3️⃣ Decide default / preferred model
        let defaultModelToSave: String
        if !userModel.isEmpty {
            // User overrides everything
            defaultModelToSave = userModel
        } else {
            // Mimic legacy behaviour – require at least one model from /models
            guard let first = fetchedModels.first else { throw AIProviderError.invalidModel }
            defaultModelToSave = first
        }

        // 4️⃣ Build configuration ---------------------------------------------
        // Keep only enabled models which still exist (plus the user-override if any)
        var retainedEnabled = previouslyEnabled
        if !fetchedModels.isEmpty {
            retainedEnabled = retainedEnabled.filter { fetchedModels.contains($0) }
        }
        // Ensure the user-preferred model is *not* duplicated in enabledModels
        if !userModel.isEmpty {
            retainedEnabled.remove(userModel) // remove if present
        }

        let config = try CustomProviderConfiguration(
            url: baseURL,
            defaultModel: defaultModelToSave,
            headers: [:],
            name: "Custom",
            enabledModels: retainedEnabled, // ← preserve!
            maxTokens: maxTokensValue,
            userPreferredModel: userModel.isEmpty ? nil : userModel,
            includeContentTypeHeader: customProviderIncludeContentType,
            apiVersion: detectedVersion,
            httpCredentialConsentEndpoint: consentEndpoint
        )
        try await CustomProviderConfiguration.save(config, apiKey: apiKey, keyManager: keyManager)

        guard current() else { return false }
        availableCustomModels = fetchedModels
        setCustomEnabledModelSet(config.enabledModels)
        customProviderApiKey = apiKey
        customProviderUserModel = userModel
        isCustomProviderValid = true
        if userModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customProviderUserModel")
        } else {
            UserDefaults.standard.set(userModel, forKey: "customProviderUserModel")
        }

        await updateAvailableModels()
        return true
    }

    func validateAzureSettings() async throws -> Bool {
        let current = validationCheck(.azure, for: .azure) { [self] in
            [azureBaseURL, azureApiKey, azureApiVersion, azureHTTPConsentEndpoint, azureCustomModel]
        }
        guard current() else { return false }
        let trimmedBase = azureBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = azureApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVersion = azureApiVersion.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let normalizedURL = normalizeAzureBaseURL(from: trimmedBase) else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Azure base URL must be provided."
            ])
        }

        guard !trimmedKey.isEmpty else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Azure API key must be provided."
            ])
        }

        guard !trimmedVersion.isEmpty else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Azure API version must be provided."
            ])
        }

        AzureOpenAIProvider.debug("Starting validation for base URL \(normalizedURL.absoluteString) using API version \(trimmedVersion)")

        let consentEndpoint = azureHTTPConsentEndpoint
        try ProviderEndpointConsent.validate(normalizedURL, apiKey: trimmedKey, consentEndpoint: consentEndpoint)
        let discoveryVersions = AzureOpenAIProvider.discoveryAPIVersions
        let models = try await AzureOpenAIProvider.discoverDeployments(
            baseURL: normalizedURL,
            apiKey: trimmedKey,
            apiVersions: discoveryVersions,
            httpCredentialConsentEndpoint: consentEndpoint,
            host: AzureOpenAIAppHost()
        )
        guard current() else { return false }
        let resolvedAPIVersion = trimmedVersion
        AzureOpenAIProvider.debug("Retrieved \(models.count) Azure deployments")

        guard !models.isEmpty else {
            AzureOpenAIProvider.debug("No deployments returned from Azure")
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "No Azure deployments were returned for this resource."
            ])
        }

        let trimmedSelection = azureCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedDescriptor: AzureOpenAIConfiguration.ModelDescriptor
        if let match = models.first(where: { $0.id == trimmedSelection }) {
            selectedDescriptor = match
        } else if let defaultID = AzureOpenAIProvider.preferredDeploymentID(from: models),
                  let fallback = models.first(where: { $0.id == defaultID })
        {
            selectedDescriptor = fallback
        } else if let first = models.first {
            selectedDescriptor = first
        } else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Unable to determine a default Azure deployment."
            ])
        }

        let finalConfig = AzureOpenAIConfiguration(
            baseURL: normalizedURL,
            apiKey: trimmedKey,
            apiVersion: resolvedAPIVersion,
            extraHeaders: nil,
            models: models,
            defaultModelID: selectedDescriptor.id,
            httpCredentialConsentEndpoint: consentEndpoint
        )

        AzureOpenAIProvider.debug("Testing Azure credentials against deployment \(selectedDescriptor.id) (base model: \(selectedDescriptor.baseModelID ?? "unknown"))")

        let validationPassed = try await aiQueriesService.testAzureOpenAIAPI(configuration: finalConfig)
        guard current() else { return false }
        guard validationPassed else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Azure deployment \(selectedDescriptor.id) did not respond as expected during final validation."
            ])
        }

        let encoder = JSONEncoder()
        let data = try encoder.encode(finalConfig)
        guard let jsonString = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "AzureValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to persist Azure configuration."
            ])
        }

        try await keyManager.saveAPIKey(jsonString, for: .azure)

        guard current() else { return false }
        azureBaseURL = normalizedURL.absoluteString
        azureApiKey = trimmedKey
        azureApiVersion = resolvedAPIVersion
        setAvailableAzureModels(AzureOpenAIProvider.mergedWithDefaultDescriptors(models))
        isAzureKeyValid = true
        AzureOpenAIProvider.debug("Azure configuration saved and validated for deployment \(selectedDescriptor.id)")

        await updateAvailableModels()
        return validationPassed
    }

    func deleteAzureKey() async throws {
        try await keyManager.deleteAPIKey(for: .azure)
        azureBaseURL = ""
        azureApiKey = ""
        azureApiVersion = "2025-04-01-preview"
        setAvailableAzureModels(AzureOpenAIProvider.defaultModelDescriptors)
        isAzureKeyValid = false
        azureCustomModel = ""
        UserDefaults.standard.removeObject(forKey: "customModelAzure")
        await updateAvailableModels()
    }

    func normalizeAzureBaseURL(from rawValue: String) -> URL? {
        var cleaned = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if !cleaned.lowercased().hasPrefix("http") {
            cleaned = "https://\(cleaned)"
        }
        if cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard var components = URLComponents(string: cleaned), let host = components.host else {
            return nil
        }
        components.scheme = components.scheme ?? "https"
        components.host = host
        components.path = ""
        guard let url = components.url, ProviderEndpointConsent.endpointIdentity(url.absoluteString) != nil else { return nil }
        return url
    }

    func updateAzureModels(ifCurrent current: () -> Bool) async {
        guard current() else { return }
        let trimmedKey = azureApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOn(.azure),
              isAzureKeyValid,
              !trimmedKey.isEmpty,
              let normalizedURL = normalizeAzureBaseURL(from: azureBaseURL)
        else {
            return
        }
        let discoveryVersions = AzureOpenAIProvider.discoveryAPIVersions
        do {
            let descriptors = try await AzureOpenAIProvider.discoverDeployments(
                baseURL: normalizedURL,
                apiKey: trimmedKey,
                apiVersions: discoveryVersions,
                httpCredentialConsentEndpoint: azureHTTPConsentEndpoint,
                host: AzureOpenAIAppHost(),
                httpClient: endpointModelClient
            )
            guard current() else { return }
            setAvailableAzureModels(AzureOpenAIProvider.mergedWithDefaultDescriptors(descriptors))
        } catch {
            guard current() else { return }
            AzureOpenAIProvider.debug("Azure deployment refresh failed: \(error)")
        }
        await updateAvailableModels()
    }

    func deleteCustomProvider() async throws {
        try await CustomProviderConfiguration.delete(keyManager: keyManager)

        UserDefaults.standard.removeObject(forKey: "customProviderUserModel")
        customProviderUserModel = ""

        customProviderURL = ""
        customProviderApiKey = ""
        isCustomProviderValid = false
        availableCustomModels = []
        setCustomEnabledModelSet([])
        customProviderMaxTokensString = "8192" // Reset to default

        await updateAvailableModels()

        UserDefaults.standard.removeObject(forKey: "CustomProviderSettings")
    }

    func fetchCustomModels(_ config: CustomProviderConfiguration, key: String, ifCurrent current: () -> Bool) async {
        guard current() else { return }
        do {
            let models = try await config.discoverModels(key: key, httpClient: endpointModelClient)
            guard current() else { return }
            availableCustomModels = models
        } catch {
            guard current() else { return }
            availableCustomModels = []
            apiSettingsViewModelDebugLog("Error fetching custom models: \(error)")
        }
    }

    func isCustomModelEnabled(_ modelName: String) -> Bool {
        customEnabledModelSet.contains(modelName)
    }

    // MARK: - Stand-alone Custom-Provider settings

    func saveCustomProviderMaxTokens() async throws {
        let input = customProviderMaxTokensString
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = Int(trimmed).flatMap { $0 > 0 ? $0 : nil }
        _ = try await editCustomProvider(.maxTokens(limit))
        if customProviderMaxTokensString == input { customProviderMaxTokensString = trimmed }
    }

    private func editCustomProvider(_ edit: CustomProviderConfiguration.MetadataEdit) async throws -> CustomProviderConfiguration {
        let current = endpointCheck(for: .customProvider, revision: SecureKeysService.changes(in: .customProviderAPI))
        guard current() else { throw AIProviderError.providerNotConfigured }
        let config = try await CustomProviderConfiguration.update(edit, address: customProviderURL, keyManager: keyManager)
        guard current() else { throw AIProviderError.providerNotConfigured }
        return config
    }

    func toggleCustomModel(_ modelName: String) async {
        do {
            let config = try await editCustomProvider(.toggleModel(modelName))
            setCustomEnabledModelSet(config.enabledModels)
            await updateAvailableModels()
        } catch {
            print("Error toggling custom model: \(error)")
        }
    }

    func fetchOpenRouterModels(ifCurrent check: (@MainActor () -> Bool)? = nil) async {
        let current = check ?? validationCheck(.openRouter) { [self] in [openRouterApiKey] }
        guard current(), !openRouterApiKey.isEmpty else { return }
        isFetchingOpenRouterModels = true
        lastErrorMessage = nil
        defer { isFetchingOpenRouterModels = false }

        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://openrouter.ai/api/v1",
                apiKey: openRouterApiKey,
                defaultModel: "openai/gpt-4o-mini",
                defaultTemperature: 0.7,
                customHeaders: [
                    "HTTP-Referer": "https://repoprompt.com/",
                    "X-Title": "Repo Prompt"
                ]
            )
            let models = try await provider.getAvailableModels()
            guard current() else { return }
            fetchedOpenRouterModels = Array(Set(models)).sorted()
        } catch {
            guard current() else { return }
            lastErrorMessage = "Failed to fetch OpenRouter models: \(error.localizedDescription)"
            fetchedOpenRouterModels = []
        }
    }

    // MARK: - Remote-model fetch helpers

    // SEARCH-HELPER: OpenAI Base URL, Custom Base URL, Normalization
    func normalizedOpenAIBaseURLAndVersion(_ raw: String?) -> (String, String?) {
        let (u, v) = OpenAIURLHelper.splitBaseURLAndVersion(raw)
        return (u?.absoluteString ?? "", v)
    }

    func updateOpenAIModels() async {
        guard isOpenAIKeyValid else { return }
        let current = validationCheck(nil, for: .openAI) { [self] in
            [openAIApiKey, openAIBaseURL, openAIHTTPConsentEndpoint, UserDefaults.standard.string(forKey: "customOpenAIVersionOverride")]
        }
        guard current() else { return }
        // A replacement in another window leaves the local custom-address form untouched.
        let revision = SecureKeysService.changes(in: .openAIAPI)
        let models: [String]
        do {
            // Compute base + version from current field (fallback to stored version if not present in field)
            let (baseFromField, versionFromField) = normalizedOpenAIBaseURLAndVersion(openAIBaseURL)
            let base = baseFromField.isEmpty ? "https://api.openai.com" : baseFromField
            let version = versionFromField ?? (UserDefaults.standard.string(forKey: "customOpenAIVersionOverride") ?? "v1")

            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: base,
                apiKey: openAIApiKey,
                defaultModel: "gpt-3.5-turbo",
                defaultTemperature: 0.7,
                apiVersion: version,
                httpCredentialConsentEndpoint: openAIHTTPConsentEndpoint,
                httpClient: endpointModelClient ?? DefaultHTTPClient.aiClient
            )
            models = try await provider.getAvailableModels()
        } catch is CancellationError {
            return
        } catch {
            models = []
        }
        guard current(), isOpenAIKeyValid, SecureKeysService.changes(in: .openAIAPI) == revision else { return }
        availableOpenAIModels = models
        await updateAvailableModels()
    }

    func updateDeepSeekModels() async {
        let current = validationCheck(.otherHTTP) { [self] in [deepSeekApiKey] }
        guard current(), isDeepSeekKeyValid else { return }
        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.deepseek.com/v1",
                apiKey: deepSeekApiKey,
                defaultModel: "deepseek-chat",
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            guard current() else { return }
            availableDeepSeekModels = models
        } catch {
            guard current() else { return }
            availableDeepSeekModels = []
        }
        await updateAvailableModels()
    }

    func updateFireworksModels() async {
        let current = validationCheck(.otherHTTP) { [self] in [fireworksApiKey] }
        guard current(), isFireworksKeyValid else { return }
        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.fireworks.ai/inference/v1",
                apiKey: fireworksApiKey,
                defaultModel: "accounts/fireworks/models/llama-v4-maverick",
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            guard current() else { return }
            availableFireworksModels = models
        } catch {
            guard current() else { return }
            availableFireworksModels = []
        }
        await updateAvailableModels()
    }

    /// Starts a subscription to the centralized Codex model polling service.
    /// Replaces the previous ephemeral-client one-shot refresh.
    func startCodexModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose else { return }
        guard isOn(.codex), codexModelsTask == nil else { return }
        let codexModelPollingService = codexModelPollingService
        codexModelsTask = Task { [weak self, codexModelPollingService] in
            guard let self else { return }

            // subscribe() starts the polling loop if idle and immediately yields the latest
            // snapshot (if available). The polling loop refreshes immediately on first tick,
            // so no explicit refreshNow() is needed here.
            let stream = await codexModelPollingService.subscribe()
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                let didPublish = await MainActor.run {
                    guard isOn(.codex), snapshot.isAuthorizedForPublication else { return false }
                    setAvailableCodexModels(snapshot.models)
                    return true
                }
                guard didPublish else { continue }
                await updateAvailableModels()
            }
        }
    }

    func stopCodexModelsSubscription() {
        codexModelsTask?.cancel()
        codexModelsTask = nil
    }

    #if DEBUG
        func test_refreshManagedCodexAccountSnapshotIfConnected() async {
            await refreshManagedCodexAccountSnapshotIfConnected()
        }

        func test_applyAuthoritativeCodexDisconnectedState() {
            applyAuthoritativeCodexDisconnectedState()
        }

        func test_startCodexModelsSubscriptionIfNeeded() {
            startCodexModelsSubscriptionIfNeeded()
        }

        var test_hasCodexModelsSubscriptionTask: Bool {
            codexModelsTask != nil
        }

        var test_hasPreparedForWindowClose: Bool {
            hasPreparedForWindowClose
        }

        var test_hasFinishedInitialStoredDataLoad: Bool {
            hasLoadedStoredData && !isLoadingStoredData
        }

        var test_initialLoadTask: Task<Void, Never>? {
            initialLoadTask
        }

        var test_hasContextBuilderProviderValidationTask: Bool {
            contextBuilderProviderValidationTask != nil
        }

        func test_cancelAndDrainCodexModelsSubscription() async {
            let task = codexModelsTask
            task?.cancel()
            codexModelsTask = nil
            await task?.value
        }
    #endif

    func updateGrokModels() async {
        let current = validationCheck(.otherHTTP) { [self] in [grokApiKey] }
        guard current(), isGrokKeyValid else { return }
        do {
            // GrokProvider inherits from OpenAIProvider, so CustomOpenAIProvider can be used for model listing
            // if Grok's /models endpoint is OpenAI-compatible.
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.x.ai/v1", // Grok API base URL for models
                apiKey: grokApiKey,
                defaultModel: "grok-3-mini-beta", // A known Grok model
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            guard current() else { return }
            availableGrokModels = models
        } catch {
            guard current() else { return }
            availableGrokModels = []
            print("Error fetching Grok models: \(error.asFriendlyString())")
        }
        await updateAvailableModels()
    }

    func updateGroqModels() async {
        let current = validationCheck(.otherHTTP) { [self] in [groqApiKey] }
        guard current(), isGroqKeyValid else { return }
        do {
            // GroqProvider inherits from OpenAIProvider, so CustomOpenAIProvider can be used for model listing
            // if Groq's /models endpoint is OpenAI-compatible.
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.groq.com/openai/v1", // Groq API base URL for models
                apiKey: groqApiKey,
                defaultModel: "moonshotai/kimi-k2-instruct", // Default Groq model
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            guard current() else { return }
            availableGroqModels = models
        } catch {
            guard current() else { return }
            availableGroqModels = []
            print("Error fetching Groq models: \(error.asFriendlyString())")
        }
        await updateAvailableModels()
    }
}
