//
//  DisposableProviderPool.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-01-08.
//

import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptHTTPProviders
import RepoPromptSettingsCore

actor DisposableProviderPool {
    /// Read for every provider. A copy kept here would outlive a changed or deleted key.
    private let keyManager: KeyManager

    init(keyManager: KeyManager) {
        self.keyManager = keyManager
    }

    /// Returns a brand-new provider every time it's called.
    func createProvider(
        for model: AIModel,
        ollamaURL: URL? = nil,
        azureConfiguration: AzureOpenAIConfiguration? = nil
    ) async throws -> AIProvider {
        let providerType = model.providerType
        // Checked here as well as in the factory because this pool reads the key first.
        try GlobalSettingsStore.sharedOptionalFeatures().require(providerType.optionalFeature)

        switch providerType {
        case .ollama:
            // For Ollama, the "key" is actually the user-typed URL
            return try await createOllamaProvider(for: providerType, ollamaURL: ollamaURL, azureConfiguration: azureConfiguration)

        case .azure:
            // For Azure, parse the stored JSON configuration
            return try await createAzureProvider(for: providerType, ollamaURL: ollamaURL, azureConfiguration: azureConfiguration)

        default:
            // For all other providers, pass the retrieved value as the API key
            return try await createStandardProvider(
                for: model,
                ollamaURL: ollamaURL,
                azureConfiguration: azureConfiguration
            )
        }
    }

    private func createOllamaProvider(
        for providerType: AIProviderType,
        ollamaURL: URL?,
        azureConfiguration: AzureOpenAIConfiguration?
    ) async throws -> AIProvider {
        let freshKeyOrNil = try? await keyManager.getAPIKey(for: providerType)

        // The user typically stores the URL in the KeyManager for Ollama
        if let typedURLStr = freshKeyOrNil, !typedURLStr.isEmpty, let typedURL = URL(string: typedURLStr) {
            // Found a valid URL from key manager
            return try await AIProviderFactory.createProvider(
                for: .ollama,
                key: "", // No actual API key for Ollama
                ollamaURL: typedURL,
                azureConfiguration: azureConfiguration
            )
        } else {
            // Fall back to default (http://localhost:11434)
            let fallbackURL = ollamaURL ?? URL(string: "http://localhost:11434")!
            return try await AIProviderFactory.createProvider(
                for: .ollama,
                key: "",
                ollamaURL: fallbackURL,
                azureConfiguration: azureConfiguration
            )
        }
    }

    private func createAzureProvider(
        for providerType: AIProviderType,
        ollamaURL: URL?,
        azureConfiguration: AzureOpenAIConfiguration?
    ) async throws -> AIProvider {
        // If an Azure config is directly provided, skip key fetching
        if let directConfig = azureConfiguration {
            return try await AIProviderFactory.createProvider(
                for: providerType,
                key: "", // We already have config
                ollamaURL: ollamaURL,
                azureConfiguration: directConfig
            )
        }

        // Endpoint and key are one stored value. Without it the factory makes a blank provider.
        var config: AzureOpenAIConfiguration?
        if let json = try? await keyManager.getAPIKey(for: providerType), !json.isEmpty {
            do {
                config = try JSONDecoder().decode(AzureOpenAIConfiguration.self, from: Data(json.utf8))
            } catch {
                AzureOpenAIProvider.debug("Failed to decode Azure configuration: \(error)")
            }
        }
        return try await AIProviderFactory.createProvider(
            for: providerType,
            key: "",
            ollamaURL: ollamaURL,
            azureConfiguration: config
        )
    }

    private func createStandardProvider(
        for model: AIModel,
        ollamaURL: URL?,
        azureConfiguration: AzureOpenAIConfiguration?
    ) async throws -> AIProvider {
        let providerType = model.providerType

        while true {
            let address = AIProviderFactory.storedAddress(for: providerType)
            // Without a readable key the provider gets none, never an earlier one.
            let key = await (try? keyManager.getAPIKey(for: providerType)) ?? ""
            let provider = try await AIProviderFactory.createProvider(
                for: providerType,
                key: key,
                ollamaURL: ollamaURL,
                azureConfiguration: azureConfiguration,
                model: model.rawValue
            )
            // A changed address can mean the old key with the new address, so start over.
            if address == AIProviderFactory.storedAddress(for: providerType) { return provider }
            await provider.dispose()
        }
    }

    /// Optional convenience helper to handle disposal automatically.
    func withProvider<T>(
        for model: AIModel,
        ollamaURL: URL? = nil,
        azureConfiguration: AzureOpenAIConfiguration? = nil,
        body: (AIProvider) async throws -> T
    ) async throws -> T {
        let provider = try await createProvider(
            for: model,
            ollamaURL: ollamaURL,
            azureConfiguration: azureConfiguration
        )
        do {
            let result = try await body(provider)
            // Dispose after successful operation
            await provider.dispose()
            return result
        } catch {
            // Dispose after error
            await provider.dispose()
            throw error
        }
    }
}
