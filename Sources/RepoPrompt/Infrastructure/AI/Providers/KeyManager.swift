import RepoPromptAIContracts
import RepoPromptSecureStorage

/// Preserve the provider-specific cache key while secure storage owns the cache.
typealias KeyManager = SecureStorageKeyManager<AIProviderType>

/// Endpoint credentials carry the revision from before the read, which can suspend on a cold cache.
enum StoredCredential: Equatable {
    case found(String)
    case absent
    case unreadable
    case endpoint(String, CustomProviderConfiguration?, SecureKeysService.Changes)
}

extension SecureStorageKeyManager where Provider == AIProviderType {
    init(secureService: SecureKeysService = SecureKeysService()) {
        self.init(secureService: secureService) { $0.secureStorageAccount }
    }

    func storedCredential(for provider: AIProviderType, accessMode: KeychainAccessMode) async throws -> StoredCredential {
        if provider == .customProvider || provider == .azure, let account = provider.secureStorageAccount {
            let revision = SecureKeysService.changes(in: account)
            let key = try await getAPIKey(for: provider, accessMode: accessMode) ?? ""
            let config = provider == .customProvider ? (try? CustomProviderConfiguration.load()) : nil
            return .endpoint(key, config, revision)
        }
        guard let key = try await getAPIKey(for: provider, accessMode: accessMode), !key.isEmpty else { return .absent }
        return .found(key)
    }
}

extension AIProviderType {
    /// Maps each provider to its frozen secure-storage account.
    var secureStorageAccount: SecureStorageAccount? {
        switch self {
        case .anthropic: .anthropicAPI
        case .openAI: .openAIAPI
        case .gemini: .geminiAPI
        case .openRouter: .openRouterAPI
        case .ollama: .ollamaURL
        case .azure: .azureAPI
        case .deepseek: .deepSeekAPI
        case .customProvider: .customProviderAPI
        case .fireworks: .fireworksAPI
        case .grok: .grokAPI
        case .groq: .groqAPI
        case .claudeCode: .claudeCodeAPI
        case .codex: .codexCLIAPI
        case .openCode: .openCodeCLIAPI
        case .cursor: .cursorCLIAPI
        case .grokBuild: .grokAPI
        case .zAI: .zAIAPI
        case .antigravity, .devin: nil
        }
    }
}
