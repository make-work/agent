import Combine
import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptHTTPProviders
import RepoPromptSecureStorage
import RepoPromptSettingsCore

/// What the keychain said about one provider's credential. An unreadable keychain is not "no key".
enum StoredCredential: Equatable {
    case found(String)
    case absent
    case unreadable
}

/// Applies the provider switches to this view model. Switching a provider off clears only what is in
/// memory: the keychain, the connected flags and the saved model choices stay as they are.
extension APISettingsViewModel {
    static let storedKeyProviders: [AIProviderType] = [
        .anthropic, .openAI, .ollama, .openRouter, .gemini, .deepseek, .fireworks, .grok, .groq, .zAI,
        .customProvider, .azure
    ]

    /// `nil` is a provider that is always available.
    func isOn(_ feature: OptionalFeature?) -> Bool {
        feature.map(featureSettings.optionalFeatures().isOn) ?? true
    }

    var providersOn: Set<OptionalFeature> {
        let features = featureSettings.optionalFeatures()
        return Set(OptionalFeature.allCases.filter { $0.isProvider && features.isOn($0) })
    }

    // MARK: - Which providers are in use

    /// Keeps providers that an existing user already set up on. Reads only saved flags and configuration.
    func recordProviderEvidence() {
        let inUse: [OptionalFeature: Bool] = [
            .openCode: isOpenCodeConnected,
            .cursor: isCursorConnected,
            .grokBuild: isGrokBuildConnected,
            .customEndpoint: (try? CustomProviderConfiguration.load()) != nil,
            .compatibleBackends: ClaudeCodeCompatibleBackendID.allCases.contains {
                AgentModelCatalog.backendIsAvailable($0, store: compatibleBackendStore)
            }
        ]
        featureSettings.recordEvidence(inUse.filter(\.value))
    }

    /// A key is read while its provider is on, or once to find out whether the provider is in use.
    func shouldReadStoredKey(for provider: AIProviderType) -> Bool {
        guard let feature = provider.optionalFeature else { return true }
        // The Z.AI key also serves the GLM backend.
        if provider == .zAI, isOn(.compatibleBackends) { return true }
        // The custom endpoint's saved configuration decides, because its key is optional.
        if feature == .customEndpoint { return isOn(feature) }
        return featureSettings.storedFeatureChoice(feature) != false
    }

    /// Settles the switches that follow a stored key, then publishes the keys that were read.
    func applyStoredCredentials(_ credentials: [AIProviderType: StoredCredential]) {
        var choices: [OptionalFeature: Bool] = [:]
        for feature in [OptionalFeature.openRouter, .azure, .otherHTTP]
            where featureSettings.storedFeatureChoice(feature) == nil && !isOn(feature)
        {
            let results = Self.storedKeyProviders.filter { $0.optionalFeature == feature }
                .map { credentials[$0] ?? .unreadable }
            if results.contains(where: { $0 != .absent && $0 != .unreadable }) {
                choices[feature] = true
            } else if results.contains(.unreadable) {
                // Not a definite answer. Behave as on for now and ask again at the next launch.
                featureSettings.recordEvidence([feature: true])
            } else {
                choices[feature] = false
            }
        }
        if !choices.isEmpty {
            featureSettings.setFeatures(choices)
        }

        for (provider, credential) in credentials {
            publish(credential, for: provider)
        }

        let unread = Self.storedKeyProviders.filter { credentials[$0] == nil }.compactMap(\.optionalFeature)
        appliedProviders.formUnion(providersOn.subtracting(unread))
    }

    func publish(_ credential: StoredCredential, for provider: AIProviderType) {
        let key: String
        switch credential {
        case let .found(value):
            key = value
        case .absent:
            key = ""
        case .unreadable:
            // Keep what is in memory. GLM stays as configured as it was; its launch reads the key itself.
            if provider == .zAI, !hasStoredZAIKey {
                hasStoredZAIKey = ClaudeCodeGLMIntegration.isConfigured()
            }
            return
        }
        if provider == .zAI {
            hasStoredZAIKey = !key.isEmpty
            setStoredKey(key, for: provider)
            refreshClaudeCodeGLMAvailability()
        } else if isOn(provider.optionalFeature) {
            setStoredKey(key, for: provider)
        }
    }

    private func setStoredKey(_ key: String, for provider: AIProviderType) {
        switch provider {
        case .anthropic:
            anthropicApiKey = key
            isAnthropicKeyValid = !key.isEmpty
        case .openAI:
            openAIApiKey = key
            isOpenAIKeyValid = !key.isEmpty
        case .ollama:
            ollamaURL = key.isEmpty ? "http://localhost:11434" : key
            isOllamaURLValid = !key.isEmpty
        case .openRouter:
            openRouterApiKey = key
            isOpenRouterKeyValid = !key.isEmpty
        case .gemini:
            geminiApiKey = key
            isGeminiKeyValid = !key.isEmpty
        case .deepseek:
            deepSeekApiKey = key
            isDeepSeekKeyValid = !key.isEmpty
        case .fireworks:
            fireworksApiKey = key
            isFireworksKeyValid = !key.isEmpty
        case .grok:
            grokApiKey = key
            isGrokKeyValid = !key.isEmpty
        case .groq:
            groqApiKey = key
            isGroqKeyValid = !key.isEmpty
        case .zAI:
            zaiApiKey = isOn(.otherHTTP) ? key : ""
            isZaiKeyValid = !zaiApiKey.isEmpty
            availableZAIModels = isZaiKeyValid ? defaultZAIModels : []
        case .customProvider:
            customProviderApiKey = key
        case .azure:
            setStoredAzureConfiguration(key)
        case .claudeCode, .codex, .openCode, .cursor, .grokBuild, .antigravity, .devin:
            break
        }
    }

    private func setStoredAzureConfiguration(_ json: String) {
        guard let config = try? JSONDecoder().decode(AzureOpenAIConfiguration.self, from: Data(json.utf8)) else {
            azureApiKey = ""
            isAzureKeyValid = false
            return
        }
        azureBaseURL = config.baseURL.absoluteString
        azureHTTPConsentEndpoint = config.httpCredentialConsentEndpoint
        azureApiKey = config.apiKey
        azureApiVersion = config.apiVersion
        setAvailableAzureModels(AzureOpenAIProvider.mergedWithDefaultDescriptors(config.models))
        isAzureKeyValid = !config.apiKey.isEmpty
        if !config.models.isEmpty, !config.models.contains(where: { $0.id == azureCustomModel }) {
            azureCustomModel = ""
            UserDefaults.standard.removeObject(forKey: "customModelAzure")
        }
    }

    func startModelFetchIfNeeded(for provider: AIProviderType) {
        switch provider {
        case .openAI where isOpenAIKeyValid:
            openAIModelsTask = Task { await self.updateOpenAIModels() }
        case .deepseek where isDeepSeekKeyValid:
            deepSeekModelsTask = Task { await self.updateDeepSeekModels() }
        case .fireworks where isFireworksKeyValid:
            fireworksModelsTask = Task { await self.updateFireworksModels() }
        case .grok where isGrokKeyValid:
            grokModelsTask = Task { await self.updateGrokModels() }
        case .groq where isGroqKeyValid:
            groqModelsTask = Task { await self.updateGroqModels() }
        case .openRouter where isOpenRouterKeyValid:
            openRouterModelsTask = Task { await self.fetchOpenRouterModels() }
        case .customProvider where isCustomProviderValid:
            customModelsTask = Task { await self.fetchCustomModels() }
        case .azure where isAzureKeyValid:
            Task { await self.updateAzureModels() }
        default:
            break
        }
    }

    // MARK: - Switching while the app runs

    func installProviderSwitchObserver() {
        featureSettings.optionalFeatureChanges
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyProviderSwitches() }
            .store(in: &cliConnectionCancellables)
    }

    /// Connecting a provider, or saving its credential, is turning it on.
    /// - Parameter provider: Skipped while loading stored keys, because the user is replacing its key.
    func turnOn(_ feature: OptionalFeature?, connecting provider: AIProviderType? = nil) {
        guard let feature else { return }
        featureSettings.setFeatures([feature: true])
        applyProviderSwitches(connecting: provider)
    }

    /// Brings this view model in line with the switches. Does nothing if it already is.
    func applyProviderSwitches(connecting: AIProviderType? = nil) {
        guard !isLoadingStoredKeys, !hasPreparedForWindowClose else { return }
        let on = providersOn
        let turnedOn = on.subtracting(appliedProviders)
        let turnedOff = appliedProviders.subtracting(on)
        guard !turnedOn.isEmpty || !turnedOff.isEmpty else { return }
        appliedProviders = on

        for feature in turnedOff {
            unload(feature)
        }
        refreshDirectConnectedCLIProviders()
        refreshAgentAvailability()
        rebuildAvailableModels()

        guard !turnedOn.isEmpty else { return }
        Task { [weak self] in
            for feature in turnedOn {
                await self?.load(feature, connecting: connecting)
            }
            await self?.updateAvailableModels()
        }
    }

    private func load(_ feature: OptionalFeature, connecting: AIProviderType?) async {
        guard isOn(feature), !hasPreparedForWindowClose else { return }
        switch feature {
        case .openCode:
            if isOpenCodeConnected { startOpenCodeModelsSubscriptionIfNeeded(workspacePath: nil) }
        case .cursor:
            if isCursorConnected { startCursorModelsSubscriptionIfNeeded(workspacePath: nil) }
        case .grokBuild:
            if isGrokBuildConnected { startGrokBuildModelsSubscriptionIfNeeded(workspacePath: nil) }
        case .devin:
            _ = await refreshCLIAvailability()
            refreshDevinModels()
        case .compatibleBackends:
            if !hasStoredZAIKey {
                await loadStoredKey(for: .zAI, feature: feature)
            }
            await loadCompatibleBackendState()
        case .openRouter, .customEndpoint, .azure, .otherHTTP:
            if feature == .customEndpoint, connecting != .customProvider {
                loadCustomProviderConfiguration()
            }
            for provider in Self.storedKeyProviders where provider.optionalFeature == feature && provider != connecting {
                await loadStoredKey(for: provider, feature: feature)
                guard isOn(feature), !hasPreparedForWindowClose else { return }
                startModelFetchIfNeeded(for: provider)
            }
        case .mobileRemote, .contextBuilder, .spotlight, .operatorPresence, .history, .branchSwitcher:
            break
        }
    }

    private func loadStoredKey(for provider: AIProviderType, feature: OptionalFeature) async {
        let credential = await loadStoredAPIKey(for: provider, accessMode: .nonInteractive(reason: .bulkSettingsLoad))
        guard isOn(feature), !hasPreparedForWindowClose else { return }
        publish(credential, for: provider)
    }

    private func unload(_ feature: OptionalFeature) {
        switch feature {
        case .openCode:
            stopOpenCodeModelsSubscription(clearModels: true)
            setContextBuilderProviderVerified(.openCode, verified: false)
        case .cursor:
            stopCursorModelsSubscription(clearModels: true)
            setContextBuilderProviderVerified(.cursor, verified: false)
        case .grokBuild:
            stopGrokBuildModelsSubscription(clearModels: true)
            setContextBuilderProviderVerified(.grokBuild, verified: false)
        case .devin:
            devinModelsTask?.cancel()
            devinModelsTask = nil
            setIsDiscoveringDevinModels(false)
            setDevinModelDiscoveryMessage(nil)
            Task { await DevinModelDiscoveryService.shared.cancelDiscovery() }
        case .compatibleBackends:
            compatibleBackendSecretPresence = [:]
        case .openRouter:
            openRouterModelsTask?.cancel()
            openRouterModelsTask = nil
            fetchedOpenRouterModels = []
        case .customEndpoint:
            customModelsTask?.cancel()
            customModelsTask = nil
            loadCustomProviderConfiguration()
        case .azure:
            setAvailableAzureModels(AzureOpenAIProvider.defaultModelDescriptors)
        case .otherHTTP:
            for task in [deepSeekModelsTask, fireworksModelsTask, grokModelsTask, groqModelsTask] {
                task?.cancel()
            }
            deepSeekModelsTask = nil
            fireworksModelsTask = nil
            grokModelsTask = nil
            groqModelsTask = nil
            availableDeepSeekModels = []
            availableFireworksModels = []
            availableGrokModels = []
            availableGroqModels = []
        case .mobileRemote, .contextBuilder, .spotlight, .operatorPresence, .history, .branchSwitcher:
            break
        }
        for provider in Self.storedKeyProviders where provider.optionalFeature == feature {
            setStoredKey("", for: provider)
        }
        // Forget the shared Z.AI key only when neither side uses it. GLM's saved state stays.
        if !isOn(.otherHTTP), !isOn(.compatibleBackends) {
            hasStoredZAIKey = false
        }
    }
}
