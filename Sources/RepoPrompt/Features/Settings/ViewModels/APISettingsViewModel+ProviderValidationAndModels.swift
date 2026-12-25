import Combine
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptFoundation
import RepoPromptHTTPProviders
import RepoPromptProcess
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import SwiftUI

extension APISettingsViewModel {
    // The functions below only test a key. `validateAndSaveKey` saves it, unless noted.

    func validateAnthropicKey(_ key: String) async throws -> Bool {
        let isValid = try await aiQueriesService.testAnthropicAPI(with: key)
        if !isValid { isAnthropicKeyValid = false }
        return isValid
    }

    /// Saves the key too, because it must be saved together with its address.
    func validateOpenAIKey(_ key: String) async throws -> Bool {
        guard !key.isEmpty else {
            isOpenAIKeyValid = false
            return false
        }
        openAIApiKey = key
        let ok = try await validateAndSaveOpenAIBaseURL()
        if !ok { isOpenAIKeyValid = false }
        return ok
    }

    // SEARCH-HELPER: OpenAI Base URL, Validate Base URL, Custom Endpoint
    /// Tests the key and address on show and saves both. Saving one alone would pair it with a saved
    /// key or address it was not tested with.
    @MainActor
    func validateAndSaveOpenAIBaseURL() async throws -> Bool {
        let revision = await keyManager.revision(of: .openAI)
        // Parse base and optional version from the user input
        if !openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           OpenAIURLHelper.normalizeBaseURL(openAIBaseURL) == nil
        {
            throw ProviderEndpointConsent.ValidationError.invalidEndpoint
        }
        let key = openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let consentEndpoint = openAIHTTPConsentEndpoint
        let (baseURLString, typedVersion) = normalizedOpenAIBaseURLAndVersion(openAIBaseURL)
        // The field does not show a saved version, so an unchanged address keeps it.
        let isSavedAddress = baseURLString == AIProviderFactory.storedAddress(for: .openAI) ?? ""
        let savedVersion = UserDefaults.standard.string(forKey: "customOpenAIVersionOverride")
        let version = typedVersion ?? (isSavedAddress ? savedVersion : nil)

        if !key.isEmpty {
            // Validate using a temporary override that *includes* the version to ensure the probe hits the correct endpoint
            let baseForTest = baseURLString.isEmpty ? "" : version.map { "\(baseURLString)/\($0)" } ?? baseURLString
            let ok = try await aiQueriesService.testOpenAIAPI(with: key, baseURL: baseForTest, httpCredentialConsentEndpoint: consentEndpoint)
            guard ok else {
                isOpenAIBaseURLValid = false
                return false
            }
        }
        try await saveOpenAI(
            key: key, baseURL: baseURLString, version: version, consentEndpoint: consentEndpoint, unchangedSince: revision
        )
        openAIBaseURL = baseURLString
        openAIHTTPConsentEndpoint = consentEndpoint
        isOpenAIBaseURLValid = !key.isEmpty && !baseURLString.isEmpty
        if !key.isEmpty {
            openAIApiKey = key
            isOpenAIKeyValid = true
            await updateOpenAIModels()
        }
        return true
    }

    /// Without a key only the address is saved, and only if no saved key would then go to it.
    /// Throws if either changed since `revision`.
    func saveOpenAI(key: String, baseURL: String, version: String?, consentEndpoint: String?, unchangedSince revision: Int) async throws {
        let storeDetails: @Sendable () -> Void = {
            UserDefaults.standard.set(version, forKey: "customOpenAIVersionOverride")
            UserDefaults.standard.set(consentEndpoint, forKey: "openAIHTTPConsentEndpoint")
        }
        if !key.isEmpty {
            try await keyManager.saveAPIKey(key, for: .openAI, unchangedSince: revision) { writeKey in
                guard baseURL != AIProviderFactory.storedAddress(for: .openAI) ?? "" else {
                    try writeKey()
                    return storeDetails()
                }
                try AIProviderFactory.replaceAddress(
                    in: "customBaseURLOpenAI", with: baseURL, meanwhile: AIProviderFactory.interruptedAddress
                ) {
                    try writeKey()
                    storeDetails()
                }
            }
            return
        }
        if let saved = try await keyManager.getAPIKey(for: .openAI), !saved.isEmpty {
            throw AIProviderError.invalidConfiguration(
                detail: "Enter the OpenAI key to use with this address. The saved key was not tested with it."
            )
        }
        try await keyManager.changeAddress(for: .openAI, unchangedSince: revision) {
            UserDefaults.standard.set(baseURL, forKey: "customBaseURLOpenAI")
            storeDetails()
        }
    }

    // SEARCH-HELPER: Reset OpenAI Base URL, Clear Custom Endpoint
    /// Like any change of address this needs a key. The saved one is on show in the key field, but it
    /// was entered for the address being reset, so it must not go to OpenAI unasked.
    @MainActor
    func resetOpenAIBaseURL() async throws -> Bool {
        let typedAddress = openAIBaseURL
        if let address = AIProviderFactory.storedAddress(for: .openAI), !address.isEmpty,
           let saved = try await keyManager.getAPIKey(for: .openAI), !saved.isEmpty,
           ["", saved].contains(openAIApiKey.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            throw AIProviderError.invalidConfiguration(
                detail: "The saved key was entered for \(address). Enter your OpenAI key first, then reset. To use the same key with OpenAI, save https://api.openai.com as the Base URL."
            )
        }
        openAIBaseURL = ""
        do {
            let ok = try await validateAndSaveOpenAIBaseURL()
            if !ok { openAIBaseURL = typedAddress }
            return ok
        } catch {
            openAIBaseURL = typedAddress
            throw error
        }
    }

    func validateOllamaURL() async throws -> Bool {
        turnOn(.otherHTTP, connecting: .ollama)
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
            availableLocalModels = models
            UserDefaults.standard.set(models, forKey: "OllamaLocalModels")
            ollamaModel = models.first ?? ""
            isOllamaURLValid = true
            validateOllamaModel()
            return true
        } catch {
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
        let revision = await keyManager.revision(of: .openRouter)
        let trimmedKey = openRouterApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            isOpenRouterKeyValid = false
            throw NSError(domain: "OpenRouterValidation", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "OpenRouter API key cannot be empty."
            ])
        }

        turnOn(.openRouter, connecting: .openRouter)
        openRouterApiKey = trimmedKey
        await fetchOpenRouterModels()
        guard !fetchedOpenRouterModels.isEmpty else {
            isOpenRouterKeyValid = false
            return false
        }
        try await keyManager.saveAPIKey(trimmedKey, for: .openRouter, unchangedSince: revision)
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

    func validateGeminiKey(_ key: String) async throws -> Bool {
        let ok = try await aiQueriesService.testGeminiAPI(with: key)
        if !ok { isGeminiKeyValid = false }
        return ok
    }

    func validateDeepSeekKey(_ key: String) async throws -> Bool {
        let ok = try await aiQueriesService.testDeepSeekAPI(with: key)
        if !ok { isDeepSeekKeyValid = false }
        return ok
    }

    func validateFireworksKey(_ key: String) async throws -> Bool {
        let ok = try await aiQueriesService.testFireworksAPI(with: key)
        if !ok { isFireworksKeyValid = false }
        return ok
    }

    func validateGrokKey(_ key: String) async throws -> Bool {
        let ok = try await aiQueriesService.testGrokAPI(with: key)
        if !ok { isGrokKeyValid = false }
        return ok
    }

    func validateGroqKey(_ key: String) async throws -> Bool {
        let ok = try await aiQueriesService.testGroqAPI(with: key)
        if !ok { isGroqKeyValid = false }
        return ok
    }

    func validateZAIKey(_ key: String) async throws -> Bool {
        let ok = try await aiQueriesService.testZAIAPI(with: key)
        if !ok {
            isZaiKeyValid = false
            availableZAIModels = []
        }
        return ok
    }

    /// Saves the key too, with the GLM address typed for it.
    func validateZAICodingPlanKey(address: String) async throws -> Bool {
        let revision = await keyManager.revision(of: .zAI)
        let trimmed = zaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        turnOn(.otherHTTP, connecting: .zAI)
        let ok: Bool
        do {
            ok = try await aiQueriesService.testZAICodingPlanAPI(with: trimmed)
        } catch {
            await markZAIValidationUnavailable()
            throw error
        }
        if ok {
            try await saveGLMKey(trimmed, address: address, unchangedSince: revision)
            invalidateCompatibleBackendTestResult(for: .glmZAI)
            hasStoredZAIKey = true
            zaiApiKey = trimmed
            isZaiKeyValid = true
            availableZAIModels = defaultZAIModels
            refreshClaudeCodeGLMAvailability()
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
        guard endpoint == nil else { return }
        withdrawConsent(for: .openAI) { UserDefaults.standard.removeObject(forKey: "openAIHTTPConsentEndpoint") }
    }

    func setCustomProviderHTTPConsent(_ endpoint: String?) throws {
        if endpoint == nil { try CustomProviderConfiguration.revokeHTTPConsent() }
        customProviderHTTPConsentEndpoint = endpoint
        guard endpoint == nil else { return }
        withdrawConsent(for: .customProvider) { try? CustomProviderConfiguration.revokeHTTPConsent() }
    }

    /// Tells the other windows. A test still running in one of them may have saved the consent again
    /// since, so it is removed once more here. After this such a save is refused.
    private func withdrawConsent(for provider: AIProviderType, _ remove: @escaping @Sendable () -> Void) {
        Task { [keyManager] in
            try await keyManager.changeAddress(for: provider, consentOnly: true, remove)
        }
    }

    func setAzureHTTPConsent(_ endpoint: String?) async throws {
        azureHTTPConsentEndpoint = endpoint
        guard endpoint == nil else { return }
        let revision = await keyManager.revision(of: .azure)
        guard let stored = try await keyManager.getAPIKey(for: .azure), !stored.isEmpty else { return }
        let config = try JSONDecoder().decode(AzureOpenAIConfiguration.self, from: Data(stored.utf8))
        guard config.httpCredentialConsentEndpoint != nil else { return }
        let encoded = try JSONEncoder().encode(config.revokingHTTPConsent())
        try await keyManager.saveAPIKey(String(decoding: encoded, as: UTF8.self), for: .azure, unchangedSince: revision)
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

    func validateCustomProvider() async throws -> Bool {
        let revision = await keyManager.revision(of: .customProvider)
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

        turnOn(.customEndpoint, connecting: .customProvider)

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
                httpCredentialConsentEndpoint: consentEndpoint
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
        try await CustomProviderConfiguration.save(config, apiKey: apiKey, keyManager: keyManager, unchangedSince: revision)

        // Refresh the cached sets so look-ups are instant
        await MainActor.run {
            setCustomEnabledModelSet(config.enabledModels)
        }

        // 5️⃣ Update in-memory / UserDefaults ----------------------------------
        await MainActor.run {
            self.availableCustomModels = fetchedModels
            self.customProviderApiKey = apiKey
            self.customProviderUserModel = userModel // keep UI in sync
            self.isCustomProviderValid = true
        }
        if userModel.isEmpty {
            UserDefaults.standard.removeObject(forKey: "customProviderUserModel")
        } else {
            UserDefaults.standard.set(userModel, forKey: "customProviderUserModel")
        }

        await updateAvailableModels()
        return true
    }

    func validateAzureSettings() async throws -> Bool {
        let revision = await keyManager.revision(of: .azure)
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
        turnOn(.azure, connecting: .azure)
        let discoveryVersions = AzureOpenAIProvider.discoveryAPIVersions
        let models = try await AzureOpenAIProvider.discoverDeployments(
            baseURL: normalizedURL,
            apiKey: trimmedKey,
            apiVersions: discoveryVersions,
            httpCredentialConsentEndpoint: consentEndpoint,
            host: AzureOpenAIAppHost()
        )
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

        try await keyManager.saveAPIKey(jsonString, for: .azure, unchangedSince: revision)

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

    @MainActor
    func updateAzureModels(httpClient: (any RepoPromptFoundation.HTTPClient)? = nil) async {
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
                httpClient: httpClient
            )
            guard !Task.isCancelled else { return }
            setAvailableAzureModels(AzureOpenAIProvider.mergedWithDefaultDescriptors(descriptors))
        } catch {
            guard !Task.isCancelled else { return }
            AzureOpenAIProvider.debug("Azure deployment refresh failed: \(error)")
        }
        await updateAvailableModels()
    }

    func deleteCustomProvider() async throws {
        try await keyManager.deleteAPIKey(for: .customProvider) { deleteKey in
            try deleteKey()
            CustomProviderConfiguration.delete()
        }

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

    func fetchCustomModels() async {
        guard isOn(.customEndpoint), let (key, address) = await savedKeyAndAddress(for: .customProvider),
              let config = try? CustomProviderConfiguration.load(), config.url == address
        else { return }

        do {
            let split = OpenAIURLHelper.splitBaseURLAndVersion(address)
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: split.base?.absoluteString ?? address,
                apiKey: key,
                defaultModel: "",
                defaultTemperature: 0.7,
                apiVersion: config.apiVersion ?? split.version,
                httpCredentialConsentEndpoint: config.httpCredentialConsentEndpoint
            )

            let models = try await provider.getAvailableModels()
            guard !Task.isCancelled else { return }
            availableCustomModels = models
        } catch {
            guard !Task.isCancelled else { return }
            availableCustomModels = []
            apiSettingsViewModelDebugLog("Error fetching custom models: \(error)")
        }
    }

    func isCustomModelEnabled(_ modelName: String) -> Bool {
        customEnabledModelSet.contains(modelName)
    }

    // MARK: - Stand-alone Custom-Provider settings

    func saveCustomProviderMaxTokens() async throws {
        // Accept blank → nil  (model default)
        let trimmed = customProviderMaxTokensString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let config = try? CustomProviderConfiguration.load() else {
            throw AIProviderError.providerNotConfigured
        }
        var newConfig = config
        if let intVal = Int(trimmed), intVal > 0 {
            newConfig.maxTokens = intVal
        } else {
            newConfig.maxTokens = nil // 0 or invalid ⇒ use provider default
        }
        try CustomProviderConfiguration.save(newConfig)
        // No need to hit the network – just update cached string so UI stays in sync
        await MainActor.run {
            self.customProviderMaxTokensString = trimmed.isEmpty ? "" : trimmed
        }
    }

    func toggleCustomModel(_ modelName: String) {
        do {
            var config = try CustomProviderConfiguration.load()
            let isEnabled = !config.enabledModels.contains(modelName)
            config.updateModelSettings(model: modelName, isEnabled: isEnabled)
            try CustomProviderConfiguration.save(config)

            // Keep the in-memory cache in sync
            if isEnabled {
                insertCustomEnabledModel(modelName)
            } else {
                removeCustomEnabledModel(modelName)
            }

            Task {
                await updateAvailableModels()
            }
        } catch {
            print("Error toggling custom model: \(error)")
        }
    }

    func fetchOpenRouterModels() async {
        guard isOn(.openRouter), !openRouterApiKey.isEmpty else {
            return
        }

        await MainActor.run {
            isFetchingOpenRouterModels = true
            lastErrorMessage = nil
        }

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
            await MainActor.run {
                self.fetchedOpenRouterModels = Array(Set(models)).sorted()
                self.isFetchingOpenRouterModels = false
            }
        } catch {
            await MainActor.run {
                self.isFetchingOpenRouterModels = false
                guard !Task.isCancelled else { return }
                self.lastErrorMessage = "Failed to fetch OpenRouter models: \(error.localizedDescription)"
                self.fetchedOpenRouterModels = []
            }
        }
    }

    // MARK: - Remote-model fetch helpers

    // SEARCH-HELPER: OpenAI Base URL, Custom Base URL, Normalization
    func normalizedOpenAIBaseURLAndVersion(_ raw: String?) -> (String, String?) {
        let (u, v) = OpenAIURLHelper.splitBaseURLAndVersion(raw)
        return (u?.absoluteString ?? "", v)
    }

    /// What a background request may use. The fields can be stale or half typed. Nil if either value
    /// changed while they were read, because then they may not belong together.
    private func savedKeyAndAddress(for provider: AIProviderType) async -> (key: String, address: String)? {
        let address = AIProviderFactory.storedAddress(for: provider)
        let credential = await loadStoredAPIKey(for: provider, accessMode: .nonInteractive(reason: .bulkSettingsLoad))
        guard address == AIProviderFactory.storedAddress(for: provider) else { return nil }
        switch credential {
        case let .found(key): return (key, address ?? "")
        case .absent: return ("", address ?? "")
        case .unreadable: return nil
        }
    }

    func updateOpenAIModels() async {
        guard isOpenAIKeyValid, let (key, address) = await savedKeyAndAddress(for: .openAI), !key.isEmpty else { return }
        let (savedBase, savedVersion) = normalizedOpenAIBaseURLAndVersion(address)
        guard address.isEmpty || !savedBase.isEmpty else { return }
        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: savedBase.isEmpty ? "https://api.openai.com" : savedBase,
                apiKey: key,
                defaultModel: "gpt-3.5-turbo",
                defaultTemperature: 0.7,
                apiVersion: UserDefaults.standard.string(forKey: "customOpenAIVersionOverride") ?? savedVersion ?? "v1",
                httpCredentialConsentEndpoint: UserDefaults.standard.string(forKey: "openAIHTTPConsentEndpoint")
            )
            let models = try await provider.getAvailableModels()
            await MainActor.run { availableOpenAIModels = models }
        } catch {
            await MainActor.run { availableOpenAIModels = [] }
        }
        await updateAvailableModels()
    }

    func updateDeepSeekModels() async {
        guard isDeepSeekKeyValid else { return }
        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.deepseek.com/v1",
                apiKey: deepSeekApiKey,
                defaultModel: "deepseek-chat",
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            await MainActor.run { availableDeepSeekModels = models }
        } catch {
            await MainActor.run { availableDeepSeekModels = [] }
        }
        await updateAvailableModels()
    }

    func updateFireworksModels() async {
        guard isFireworksKeyValid else { return }
        do {
            let provider = CustomOpenAIProvider(
                host: CustomOpenAIAppHost(), baseURL: "https://api.fireworks.ai/inference/v1",
                apiKey: fireworksApiKey,
                defaultModel: "accounts/fireworks/models/llama-v4-maverick",
                defaultTemperature: 0.7
            )
            let models = try await provider.getAvailableModels()
            await MainActor.run { availableFireworksModels = models }
        } catch {
            await MainActor.run { availableFireworksModels = [] }
        }
        await updateAvailableModels()
    }

    /// Starts a subscription to the centralized Codex model polling service.
    /// Replaces the previous ephemeral-client one-shot refresh.
    func startCodexModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose else { return }
        guard codexModelsTask == nil else { return }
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
                    guard snapshot.isAuthorizedForPublication else { return false }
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
        guard isGrokKeyValid else { return }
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
            await MainActor.run { availableGrokModels = models }
        } catch {
            await MainActor.run { availableGrokModels = [] }
            print("Error fetching Grok models: \(error.asFriendlyString())")
        }
        await updateAvailableModels()
    }

    func updateGroqModels() async {
        guard isGroqKeyValid else { return }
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
            await MainActor.run { availableGroqModels = models }
        } catch {
            await MainActor.run { availableGroqModels = [] }
            print("Error fetching Groq models: \(error.asFriendlyString())")
        }
        await updateAvailableModels()
    }
}
