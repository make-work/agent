import Combine
import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptHTTPProviders
import RepoPromptSecureStorage
import RepoPromptSettingsCore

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

    // MARK: - Stored keys

    func shouldReadStoredKey(for provider: AIProviderType) -> Bool {
        // The Z.AI key also serves the GLM backend.
        isOn(provider.optionalFeature) || (provider == .zAI && isOn(.glmZAI))
    }

    func applyStoredCredentials(_ credentials: [AIProviderType: StoredCredential], setupPending: Bool) {
        for (provider, credential) in credentials {
            publish(credential, for: provider, setupPending: setupPending)
        }

        let unread = Self.storedKeyProviders.filter { credentials[$0] == nil }.compactMap(\.optionalFeature)
        appliedProviders.formUnion(providersOn.subtracting(unread))
    }

    func publish(_ credential: StoredCredential, for provider: AIProviderType, setupPending: Bool? = nil) {
        let key: String
        switch credential {
        case let .endpoint(value, config, revision):
            guard let account = provider.secureStorageAccount, isOn(provider.optionalFeature),
                  !Task.isCancelled, !windowCloseRequested, !hasPreparedForWindowClose,
                  SecureKeysService.changes(in: account) == revision else { return }
            let setupPending = setupPending ?? AgentOnboardingGate.isSetupPending
            if provider == .customProvider {
                customModelsTask?.cancel()
                applyCustomProviderConfiguration(config, key: value)
                guard let config, !setupPending else { return }
                let current = endpointCheck(for: provider, revision: revision)
                customModelsTask = Task { await self.fetchCustomModels(config, key: value, ifCurrent: current) }
            } else {
                azureModelsTask?.cancel()
                setStoredAzureConfiguration(value)
                guard isAzureKeyValid, !setupPending else { return }
                let current = endpointCheck(for: provider, revision: revision)
                azureModelsTask = Task { await self.updateAzureModels(ifCurrent: current) }
            }
            return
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
        if azureBaseURL != config.baseURL.absoluteString { azureApiKey = "" }
        azureBaseURL = config.baseURL.absoluteString
        azureHTTPConsentEndpoint = config.httpCredentialConsentEndpoint
        azureApiVersion = config.apiVersion
        azureApiKey = config.apiKey
        setAvailableAzureModels(AzureOpenAIProvider.mergedWithDefaultDescriptors(config.models))
        isAzureKeyValid = !config.apiKey.isEmpty
        if !config.models.isEmpty, !config.models.contains(where: { $0.id == azureCustomModel }) {
            azureCustomModel = ""
            UserDefaults.standard.removeObject(forKey: "customModelAzure")
        }
    }

    func endpointCheck(for provider: AIProviderType, revision: SecureKeysService.Changes? = nil) -> () -> Bool {
        guard let account = provider.secureStorageAccount else { return { false } }
        let current = validationCheck(provider.optionalFeature) { [self] in
            provider == .customProvider
                ? [customProviderURL, customProviderApiKey, customProviderHTTPConsentEndpoint]
                : [azureBaseURL, azureApiKey, azureApiVersion, azureHTTPConsentEndpoint]
        }
        return { current() && (revision == nil || SecureKeysService.changes(in: account) == revision) }
    }

    func startModelFetchIfNeeded(for provider: AIProviderType, setupPending: Bool? = nil) {
        guard !(setupPending ?? AgentOnboardingGate.isSetupPending) else { return }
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
        default:
            break
        }
    }

    // MARK: - Switching while the app runs

    func installProviderSwitchObserver() {
        var previous = featureSettings.optionalFeatures()
        featureSettings.optionalFeatureChanges
            .handleEvents(receiveOutput: { [weak self] features in
                let old = previous
                previous = features
                if !features.isOn(.codex) { self?.cancelSettingsLogin() }
                self?.contextBuilderSwitchesChanged(from: old, to: features)
                // Deferred reconciliation can collapse a rapid Off/On into no change.
                if let self, old.isOn(.claudeCode) != features.isOn(.claudeCode) {
                    if !features.isOn(.claudeCode) { cancelClaudeCLIStatusRefresh() }
                    else if !isLoadingStoredKeys { refreshSettingsCLIStatus() }
                }
            })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyProviderSwitches() }
            .store(in: &cliConnectionCancellables)
    }

    /// Every window has its own copy of the keys and tests with it.
    func installStoredKeyObserver() {
        NotificationCenter.default.publisher(for: .storedKeyDidChange)
            .compactMap { $0.object as? SecureStorageAccount }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.reloadStoredKey(in: $0) }
            .store(in: &cliConnectionCancellables)
    }

    func reloadStoredKey(in account: SecureStorageAccount) {
        // A running load may hold the old key and would publish it last.
        guard !isLoadingStoredKeys else {
            accountsChangedDuringLoad.insert(account)
            return
        }
        guard let provider = Self.storedKeyProviders.first(where: { $0.secureStorageAccount == account }) else { return }
        Task { [weak self] in
            guard let self, shouldReadStoredKey(for: provider), !hasPreparedForWindowClose else { return }
            let credential = await loadStoredAPIKey(for: provider, accessMode: .nonInteractive(reason: .bulkSettingsLoad))
            guard shouldReadStoredKey(for: provider), !hasPreparedForWindowClose else { return }
            // Leave another window's form alone on replacement. A deletion clears only the key.
            if case let .endpoint(key, _, revision) = credential {
                guard key.isEmpty, SecureKeysService.changes(in: account) == revision else { return }
                setStoredKey("", for: provider)
            } else {
                guard credential == .absent || !hasCustomAddress(provider) else { return }
                publish(credential, for: provider)
            }
            await updateAvailableModels()
        }
    }

    private func hasCustomAddress(_ provider: AIProviderType) -> Bool {
        switch provider {
        case .customProvider, .azure: true
        case .openAI: !openAIBaseURL.isEmpty || UserDefaults.standard.string(forKey: "customBaseURLOpenAI")?.isEmpty == false
        default: false
        }
    }

    /// Connecting a provider, or saving its credential, is turning it on.
    /// - Parameter provider: Skipped while loading stored keys, because the user is replacing its key.
    func turnOn(_ feature: OptionalFeature?, connecting provider: AIProviderType? = nil) {
        guard let feature else { return }
        guard saveProviderSwitch(feature, enabled: true) else { return }
        applyProviderSwitches(connecting: provider)
    }

    func saveProviderSwitch(_ feature: OptionalFeature, enabled: Bool) -> Bool {
        let saved = featureSettings.setFeatures([feature: enabled])
        connectorSaveError = saved ? nil : "Couldn’t save the change to \(feature.name). Try again."
        return saved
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
        case .codex:
            if isCodexConnected, isVerifiedContextBuilderProvider(.codexExec) { startCodexModelsSubscriptionIfNeeded() }
        case .claudeCode:
            break
        case .antigravity:
            _ = await refreshCLIAvailability()
            startAntigravityModelsSubscriptionIfNeeded()
        case .glmZAI, .kimiCode, .customClaudeCompatible:
            if feature == .glmZAI, !hasStoredZAIKey {
                await loadStoredKey(for: .zAI, feature: feature)
            }
            await loadCompatibleBackendState()
        case .openRouter, .customEndpoint, .azure, .otherHTTP:
            for provider in Self.storedKeyProviders where provider.optionalFeature == feature && provider != connecting {
                await loadStoredKey(for: provider, feature: feature)
                guard isOn(feature), !hasPreparedForWindowClose else { return }
                startModelFetchIfNeeded(for: provider)
            }
        case .mobileRemote, .contextBuilder, .spotlight, .operatorPresence, .agentsMapLiveState, .history, .branchSwitcher:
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
        case .cursor:
            stopCursorModelsSubscription(clearModels: true)
        case .grokBuild:
            stopGrokBuildModelsSubscription(clearModels: true)
        case .devin:
            devinModelsTask?.cancel()
            devinModelsTask = nil
            setIsDiscoveringDevinModels(false)
            setDevinModelDiscoveryMessage(nil)
            Task { await DevinModelDiscoveryService.shared.cancelDiscovery() }
        case .codex:
            stopCodexModelsSubscription()
            setAvailableCodexModels([])
        case .claudeCode:
            break
        case .antigravity:
            antigravityModelsTask?.cancel()
            antigravityModelsTask = nil
        case .glmZAI, .kimiCode, .customClaudeCompatible:
            for id in ClaudeCodeCompatibleBackendID.allCases where id.connectorFeature == feature {
                compatibleBackendSecretPresence[id] = nil
                invalidateCompatibleBackendTestResult(for: id)
            }
        case .openRouter:
            openRouterModelsTask?.cancel()
            openRouterModelsTask = nil
            fetchedOpenRouterModels = []
        case .customEndpoint:
            customModelsTask?.cancel()
            customModelsTask = nil
            applyCustomProviderConfiguration(nil, key: "")
        case .azure:
            azureModelsTask?.cancel()
            azureModelsTask = nil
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
        case .mobileRemote, .contextBuilder, .spotlight, .operatorPresence, .agentsMapLiveState, .history, .branchSwitcher:
            break
        }
        for provider in Self.storedKeyProviders where provider.optionalFeature == feature {
            setStoredKey("", for: provider)
        }
        // Forget the shared Z.AI key only when neither side uses it. GLM's saved state stays.
        if !isOn(.otherHTTP), !isOn(.glmZAI) {
            hasStoredZAIKey = false
        }
    }
}
