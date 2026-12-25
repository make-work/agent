import Foundation
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore

/// Core facade for GLM/Z.ai Claude-compatible helpers.
///
/// UserDefaults configuration flags and notification names stay in core; model
/// normalization/catalog rules are delegated to the provider package via
/// `ClaudeCompatibleProviderRuntimeBridge`.
enum ClaudeCodeGLMIntegration {
    static let configuredDefaultsKey = "ClaudeCodeGLMZAIConfigured"
    static let defaultModelRawValue = ClaudeCompatibleProviderRuntimeBridge.glmDefaultModelRawValue
    static let haikuEquivalentModelRawValue = ClaudeCompatibleProviderRuntimeBridge.glmHaikuEquivalentModelRawValue
    static let opusEquivalentModelRawValue = ClaudeCompatibleProviderRuntimeBridge.glmOpusEquivalentModelRawValue
    static let defaultRequestedModelRawValue = ClaudeCompatibleProviderRuntimeBridge.glmDefaultRequestedModelRawValue
    static let haikuRequestedModelRawValue = ClaudeCompatibleProviderRuntimeBridge.glmHaikuRequestedModelRawValue
    static let opusRequestedModelRawValue = ClaudeCompatibleProviderRuntimeBridge.glmOpusRequestedModelRawValue
    static let supportedModelRawValues = ClaudeCompatibleProviderRuntimeBridge.glmSupportedModelRawValues

    static func isGLMModel(_ rawModel: String?) -> Bool {
        isGLMModel(rawModel, config: ClaudeCodeCompatibleBackendStore.shared.config(for: .glmZAI))
    }

    static func isGLMModel(
        _ rawModel: String?,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> Bool {
        ClaudeCompatibleProviderRuntimeBridge.isGLMModel(rawModel, config: config)
    }

    static func isConfigured(defaults: UserDefaults = .standard) -> Bool {
        ClaudeCodeCompatibleBackendIntegration.isConfigured(.glmZAI, defaults: defaults)
    }

    @discardableResult
    static func setConfigured(_ isConfigured: Bool, defaults: UserDefaults = .standard) -> Bool {
        ClaudeCodeCompatibleBackendIntegration.setConfigured(isConfigured, for: .glmZAI, defaults: defaults)
    }

    static func environment(apiKey: String) throws -> [String: String] {
        try ClaudeCodeCompatibleBackendIntegration.environment(
            config: ClaudeCodeCompatibleBackendStore.shared.config(for: .glmZAI),
            apiKey: apiKey
        )
    }

    static func normalizedRequestedModel(_ rawModel: String?) -> String? {
        ClaudeCompatibleProviderRuntimeBridge.normalizedRequestedModel(rawModel)
    }

    static func normalizedGLMModel(_ rawModel: String?) -> String? {
        normalizedGLMModel(rawModel, config: ClaudeCodeCompatibleBackendStore.shared.config(for: .glmZAI))
    }

    static func displayName(forRequestedModelRaw rawModel: String?) -> String? {
        option(forRequestedModelRaw: rawModel)?.displayName
    }

    static func description(forRequestedModelRaw rawModel: String?) -> String? {
        option(forRequestedModelRaw: rawModel)?.description
    }

    static func normalizedGLMModel(
        _ rawModel: String?,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> String? {
        ClaudeCompatibleProviderRuntimeBridge.normalizedGLMModel(rawModel, config: config)
    }

    static func normalizedSlotModel(
        _ rawModel: String?,
        config: ClaudeCodeCompatibleBackendConfig
    ) -> String? {
        ClaudeCompatibleProviderRuntimeBridge.normalizedSlotModel(
            rawModel,
            config: config
        )
    }

    private static func option(forRequestedModelRaw rawModel: String?) -> ClaudeCompatiblePluginModelOption? {
        guard let canonical = normalizedGLMModel(rawModel) else { return nil }
        let snapshot = ClaudeCompatibleProviderRuntimeBridge.modelCatalogSnapshot(
            pluginID: .zaiClaudeCode,
            backendConfig: ClaudeCodeCompatibleBackendStore.shared.config(for: .glmZAI),
            includeEffortVariants: false
        )
        return snapshot.options.first {
            $0.rawValue.caseInsensitiveCompare(canonical) == .orderedSame
        }
    }
}

struct ClaudeCodeLaunchEnvironmentResolver: ClaudeCodeLaunchEnvironmentResolving {
    typealias ZAIKeyProvider = @Sendable () async throws -> String?
    typealias BackendSecretProvider = @Sendable (_ backendID: ClaudeCodeCompatibleBackendID) async throws -> String?

    private let zaiKeyProvider: @Sendable (KeychainAccessMode) async throws -> String?
    private let backendSecretProvider: @Sendable (ClaudeCodeCompatibleBackendID, KeychainAccessMode) async throws -> String?
    private let backendStore: ClaudeCodeCompatibleBackendStore

    init(backendStore: ClaudeCodeCompatibleBackendStore = .shared) {
        zaiKeyProvider = { accessMode in
            // A manager kept here would not see a key saved later in Settings.
            try await KeyManager().getAPIKey(for: .zAI, accessMode: accessMode)
        }
        backendSecretProvider = { id, accessMode in
            try await backendStore.secret(for: id, accessMode: accessMode)
        }
        self.backendStore = backendStore
    }

    init(
        zaiKeyProvider: @escaping ZAIKeyProvider,
        backendSecretProvider: BackendSecretProvider? = nil,
        backendStore: ClaudeCodeCompatibleBackendStore = .shared
    ) {
        self.zaiKeyProvider = { _ in try await zaiKeyProvider() }
        self.backendSecretProvider = { id, accessMode in
            if let backendSecretProvider { return try await backendSecretProvider(id) }
            return try await backendStore.secret(for: id, accessMode: accessMode)
        }
        self.backendStore = store
    }

    func resolve(
        variant: ClaudeCodeRuntimeVariant,
        requestedModel: String?
    ) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
        try await resolve(variant: variant, requestedModel: requestedModel, accessMode: .interactive)
    }

    func resolveWithoutPrompt(
        variant: ClaudeCodeRuntimeVariant,
        requestedModel: String?
    ) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
        try await resolve(
            variant: variant,
            requestedModel: requestedModel,
            accessMode: .nonInteractive(reason: .backgroundAvailabilityCheck)
        )
    }

    private func resolve(
        variant: ClaudeCodeRuntimeVariant,
        requestedModel: String?,
        accessMode: KeychainAccessMode
    ) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
        try GlobalSettingsStore.sharedOptionalFeatures().require(variant.agentKind.optionalFeature)
        while true {
            let address = variant.compatibleBackendID.map { backendStore.config(for: $0).baseURL }
            let environment = try await ClaudeCompatibleProviderRuntimeBridge.resolveLaunchEnvironment(
                variant: variant,
                requestedModel: requestedModel,
                backendConfigProvider: { backendStore.config(for: $0) },
                zaiKeyProvider: { try await zaiKeyProvider(accessMode) },
                backendSecretProvider: { try await backendSecretProvider($0, accessMode) }
            )
            // A changed address can mean the old key with the new address, so start over.
            if address == variant.compatibleBackendID.map({ backendStore.config(for: $0).baseURL }) { return environment }
        }
    }
}
