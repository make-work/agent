import Combine
import os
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

@MainActor
public class APISettingsViewModel: ObservableObject {
    @Published var openRouterConfig: OpenRouterConfiguration = ProviderConfigurationManager.shared.getOpenRouterConfiguration() {
        didSet {
            ProviderConfigurationManager.shared.saveOpenRouterConfiguration(openRouterConfig)
        }
    }

    @Published var azureHTTPConsentEndpoint: String?
    @Published var azureBaseURL: String = "" {
        didSet {
            if azureHTTPConsentEndpoint != ProviderEndpointConsent.endpointIdentity(azureConsentURL) {
                azureHTTPConsentEndpoint = nil
            }
        }
    }

    @Published var azureApiKey: String = ""
    @Published var azureApiVersion: String = "2025-04-01-preview"
    @Published private(set) var availableAzureModels: [AzureOpenAIConfiguration.ModelDescriptor] = AzureOpenAIProvider.defaultModelDescriptors
    @Published var isAzureKeyValid: Bool = false
    @Published var azureCustomModel: String = UserDefaults.standard.string(forKey: "customModelAzure") ?? ""
    @Published var anthropicApiKey: String = ""
    @Published var openAIApiKey: String = ""
    @Published var openAIHTTPConsentEndpoint: String? = UserDefaults.standard.string(forKey: "openAIHTTPConsentEndpoint")

    @Published var openAIBaseURL: String = UserDefaults.standard.string(forKey: "customBaseURLOpenAI") ?? "" {
        didSet {
            if openAIHTTPConsentEndpoint != ProviderEndpointConsent.endpointIdentity(openAIConsentURL) {
                openAIHTTPConsentEndpoint = nil
            }
        }
    }

    @Published var isOpenAIBaseURLValid: Bool = false
    @Published var openAIServiceTier: String = UserDefaults.standard.string(forKey: "openAIServiceTier") ?? "auto"
    @Published var openAIShowServiceTierVariants: Bool = UserDefaults.standard.bool(forKey: "openAIShowServiceTierVariants")
    @Published var ollamaURL: String = "http://localhost:11434"
    @Published var customProviderHTTPConsentEndpoint: String?
    @Published var customProviderURL: String = "" {
        didSet {
            if customProviderHTTPConsentEndpoint != ProviderEndpointConsent.endpointIdentity(customProviderConsentURL) {
                customProviderHTTPConsentEndpoint = nil
            }
        }
    }

    @Published var customProviderApiKey: String = ""
    @Published var isCustomProviderValid: Bool = false
    @Published private(set) var keychainAccessDiagnostics: [APIKeychainAccessDiagnostic] = []
    @Published var availableCustomModels: [String] = []
    // Cached set for quick lookup – avoids repeated UserDefaults decoding
    @Published private(set) var customEnabledModelSet: Set<String> = []
    @Published var customProviderUserModel: String = UserDefaults.standard.string(forKey: "customProviderUserModel") ?? ""
    @Published var customProviderIncludeContentType: Bool = false

    @Published var geminiApiKey: String = ""
    @Published var isGeminiKeyValid: Bool = false
    @Published var isAnthropicKeyValid: Bool = false
    @Published var isOpenAIKeyValid: Bool = false
    @Published var isOllamaURLValid: Bool = false
    @Published var isOllamaModelValid: Bool = false
    @Published private(set) var availableModels: [AIModel] = []
    @Published var availableLocalModels: [String] = []
    @AppStorage("ollamaModel") var ollamaModel: String = ""

    // NEW:
    @Published var deepSeekApiKey: String = ""
    @Published var isDeepSeekKeyValid: Bool = false

    // NEW: Fireworks
    @Published var fireworksApiKey: String = ""
    @Published var isFireworksKeyValid: Bool = false

    // NEW: Grok
    @Published var grokApiKey: String = ""
    @Published var isGrokKeyValid: Bool = false

    // NEW: Groq
    @Published var groqApiKey: String = ""
    @Published var isGroqKeyValid: Bool = false

    // NEW: Z.AI
    @Published var zaiApiKey: String = ""
    @Published var isZaiKeyValid: Bool = false

    /// Invalidate outstanding folder choices even after disconnecting and reconnecting the same account.
    private(set) var cliConnectionRevisions: [AgentProviderKind: UInt64] = [:]

    @Published var connectorSaveError: String?

    /// Claude Code
    @Published var isClaudeCodeConnected: Bool = UserDefaults.standard.bool(forKey: "ClaudeCodeConnected") {
        didSet { if oldValue != isClaudeCodeConnected { connectionFlagChanged(.claudeCode) } }
    }

    @Published private(set) var claudeCodeCLIStatus: ClaudeCodeCLIStatus = UserDefaults.standard.bool(forKey: "ClaudeCodeConnected") ? .binaryPresent : .unknown
    @Published var claudeCodeError: String? = nil
    var claudeCodeLogCollector: CLIProcessLogCollector?

    var showsClaudeCodeConnectedBadge: Bool {
        isClaudeCodeConnected && claudeCodeError == nil
    }

    var isClaudeCodeBinaryPresent: Bool {
        isClaudeCodeConnected || claudeCodeCLIStatus.binaryPresent
    }

    var isClaudeCodeAccountAuthorized: Bool {
        isClaudeCodeConnected
    }

    var hasActiveClaudeCompatibleBackend: Bool {
        ClaudeCodeCompatibleBackendID.allCases.contains { compatibleBackendIsActive($0) }
    }

    var isClaudeFamilyModelProviderAvailable: Bool {
        // Regular chat/oracle Claude Code models still route through the standard
        // Claude Code provider. Compatible backends are agent-mode runtimes, so do
        // not make `.claudeCode` chat models selectable from compatible backend state.
        isOn(.claudeCode) && isClaudeCodeConnected
    }

    /// Codex CLI
    @Published var isCodexConnected: Bool = UserDefaults.standard.bool(forKey: "CodexCLIConnected") {
        didSet {
            guard oldValue != isCodexConnected else { return }
            if !isCodexConnected { CodexManagedAuthRecoveryService.shared.allowanceEpoch.invalidate() }
            connectionFlagChanged(.codexExec)
        }
    }

    @Published var codexError: String? = nil
    @Published private(set) var codexConnectionPhase: CodexConnectionPhase = UserDefaults.standard.bool(forKey: "CodexCLIConnected") ? .connected(resolvedExecutable: nil) : .idle
    @Published private(set) var codexManagedLoginFlow: CodexManagedLoginFlow?
    @Published private(set) var managedCodexAccount: CodexManagedAccount? {
        didSet { if oldValue != managedCodexAccount { cliConnectionRevisions[.codexExec, default: 0] &+= 1 } }
    }

    @Published private(set) var availableCodexModels: [CodexAppServerClient.RemoteModel] = []
    var codexLogCollector: CLIProcessLogCollector?
    var codexManagedLoginOperationID: UUID?
    var setupSignInTask: Task<Void, Never>?
    @Published var settingsDeviceCode: CodexManagedChatgptDeviceCode?
    /// OpenCode CLI / ACP
    @Published var isOpenCodeConnected: Bool = UserDefaults.standard.bool(forKey: "OpenCodeCLIConnected") {
        didSet { if oldValue != isOpenCodeConnected { connectionFlagChanged(.openCode) } }
    }

    @Published var openCodeError: String? = nil
    @Published private(set) var availableOpenCodeModelOptions: [AgentModelOption] = []
    var openCodeLogCollector: CLIProcessLogCollector?
    /// Cursor Agent CLI / ACP
    @Published var isCursorConnected: Bool = UserDefaults.standard.bool(forKey: "CursorCLIConnected") {
        didSet { if oldValue != isCursorConnected { connectionFlagChanged(.cursor) } }
    }

    @Published var cursorError: String? = nil
    @Published private(set) var availableCursorModelOptions: [AgentModelOption] = []
    var cursorLogCollector: CLIProcessLogCollector?
    /// Grok Build CLI / ACP
    @Published var isGrokBuildConnected: Bool = UserDefaults.standard.bool(forKey: "GrokBuildCLIConnected") {
        didSet { if oldValue != isGrokBuildConnected { connectionFlagChanged(.grokBuild) } }
    }

    @Published var grokBuildError: String? = nil
    @Published private(set) var availableGrokBuildModelOptions: [AgentModelOption] = []
    var grokBuildLogCollector: CLIProcessLogCollector?

    /// Installed-runtime inputs are refreshed when CLI Providers is shown.
    @Published private(set) var isAntigravityRuntimeInstalled = false
    @Published private(set) var isAntigravityCLIInstalled = false
    @Published private(set) var isAntigravityConnected = false
    @Published private(set) var isTestingAntigravity = false
    @Published private(set) var antigravityError: String?
    var antigravityModelsTask: Task<Void, Never>?

    enum AntigravitySetupStatus: String {
        case notInstalled = "Not Installed"
        case installed = "Installed"
        case connected = "Connected"
    }

    var antigravitySetupStatus: AntigravitySetupStatus {
        guard isAntigravityRuntimeInstalled else { return .notInstalled }
        return isAntigravityConnected ? .connected : .installed
    }

    @Published private(set) var isDevinRuntimeInstalled = false
    @Published private(set) var directConnectedCLIProviders: Set<AgentProviderKind> = []
    var onConnectionsChange: (() -> Void)?

    /// CLI connection flags are persisted configuration hints, not proof that the provider is
    /// usable in the current process. Context Builder restoration waits for this validation pass
    /// before accepting or replacing a saved provider/model selection.
    @Published private(set) var isContextBuilderProviderValidationComplete = false
    @Published private(set) var contextBuilderVerifiedCLIProviders: Set<AgentProviderKind> = []
    var contextBuilderProviderValidationTask: ContextBuilderProviderValidation?
    let claudeAccountProbe: ClaudeAccountProbe

    @Published var openRouterApiKey: String = ""
    @Published var isOpenRouterKeyValid: Bool = false
    @Published var customOpenRouterModels: [String] = []
    @Published var validOpenRouterModels: Set<String> = []

    // New properties for fetched OpenRouter models
    @Published var fetchedOpenRouterModels: [String] = []
    @Published var openRouterModelsSearchText: String = ""

    // Per-provider custom model strings (persisted to UserDefaults)
    @Published var openAICustomModel: String = UserDefaults.standard.string(forKey: "customModelOpenAI") ?? ""
    @Published var anthropicCustomModel: String = UserDefaults.standard.string(forKey: "customModelAnthropic") ?? ""
    @Published var geminiCustomModel: String = UserDefaults.standard.string(forKey: "customModelGemini") ?? ""
    @Published var deepSeekCustomModel: String = UserDefaults.standard.string(forKey: "customModelDeepSeek") ?? ""
    @Published var fireworksCustomModel: String = UserDefaults.standard.string(forKey: "customModelFireworks") ?? ""
    @Published var grokCustomModel: String = UserDefaults.standard.string(forKey: "customModelGrok") ?? "" // NEW
    @Published var groqCustomModel: String = UserDefaults.standard.string(forKey: "customModelGroq") ?? "" // NEW
    @Published var zaiCustomModel: String = UserDefaults.standard.string(forKey: "customModelZAI") ?? ""
    @Published var isFetchingOpenRouterModels: Bool = false
    @AppStorage("includeDefaultOpenRouterModels") var includeDefaultOpenRouterModels: Bool = true

    @Published var isAddingCustomModel = false
    @Published var lastErrorMessage: String?

    // NEW – fetched model lists per provider
    @Published var availableOpenAIModels: [String] = []
    @Published var availableDeepSeekModels: [String] = []
    @Published var availableFireworksModels: [String] = []
    @Published var availableGrokModels: [String] = [] // NEW
    @Published var availableGroqModels: [String] = [] // NEW
    @Published var availableZAIModels: [String] = []

    // ── Model-list fetch tasks (one per provider) ───────────────────────────
    var openAIModelsTask: Task<Void, Never>?
    var deepSeekModelsTask: Task<Void, Never>?
    var fireworksModelsTask: Task<Void, Never>?
    var grokModelsTask: Task<Void, Never>? // NEW
    var groqModelsTask: Task<Void, Never>? // NEW
    var codexModelsTask: Task<Void, Never>?
    var openCodeModelsTask: Task<Void, Never>?
    var cursorModelsTask: Task<Void, Never>?
    var cursorModelsRefreshTask: Task<Void, Never>?
    @Published private(set) var isDiscoveringCursorModels = false
    @Published private(set) var cursorModelDiscoveryMessage: String?
    var grokBuildModelsTask: Task<Void, Never>?
    var devinModelsTask: Task<Void, Never>?
    @Published private(set) var isDiscoveringDevinModels = false
    @Published private(set) var devinModelDiscoveryMessage: String?
    var azureModelsTask: Task<Void, Never>?
    var openRouterModelsTask: Task<Void, Never>?
    var customModelsTask: Task<Void, Never>?
    var initialLoadTask: Task<Void, Never>?
    var cliConnectionCancellables = Set<AnyCancellable>()
    var hasLoadedStoredData = false
    var isLoadingStoredData = false
    var hasStoredZAIKey = false
    var latestKeyValidation: [AIProviderType: UUID] = [:]
    /// Providers whose stored keys and subscriptions this view model has loaded.
    var appliedProviders: Set<OptionalFeature> = []
    /// Switches flipped while stored keys load are applied when the load ends.
    var isLoadingStoredKeys = false
    var accountsChangedDuringLoad: Set<SecureStorageAccount> = []
    var agentAvailabilityCancellable: AnyCancellable?

    /// Current Claude Code-compatible backend configurations (GLM/Z.ai, Kimi, Custom), keyed by backend ID.
    ///
    /// SEARCH-HELPER: Claude-Compatible Backends settings state, compatibleBackendConfigs,
    /// Claude Code GLM mapping edits, Kimi Code settings, Custom Claude-compatible backend
    @Published var compatibleBackendConfigs: [ClaudeCodeCompatibleBackendID: ClaudeCodeCompatibleBackendConfig] = [:]

    /// Whether each Claude Code-compatible backend has a stored API secret. For `.glmZAI`
    /// this mirrors the shared Z.ai API provider key; for other backends it reflects
    /// the backend-specific secret in `ClaudeCodeCompatibleBackendStore`.
    @Published var compatibleBackendSecretPresence: [ClaudeCodeCompatibleBackendID: Bool] = [:]
    @Published private(set) var compatibleBackendLastTestResult: [ClaudeCodeCompatibleBackendID: ClaudeCompatibleBackendTestResult] = [:]

    let compatibleBackendStore: ClaudeCodeCompatibleBackendStore = .shared

    let defaultZAIModels = ["glm-5.2", "glm-5.1", "glm-5", "glm-5-turbo", "glm-4.7", "glm-4.7-flash", "glm-4.6", "glm-4.5", "glm-4.5-air", "glm-4.5-flash"]

    var agentModeAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: isClaudeCodeConnected,
            codexAvailable: isCodexConnected,
            openCodeAvailable: isOpenCodeConnected,
            cursorAvailable: isCursorConnected,
            grokBuildAvailable: isGrokBuildConnected,
            antigravityAvailable: isAntigravityRuntimeInstalled,
            antigravityCLIAvailable: isAntigravityCLIInstalled,
            devinAvailable: isDevinRuntimeInstalled,
            zaiConfigured: compatibleBackendIsActive(.glmZAI),
            kimiConfigured: compatibleBackendIsActive(.kimi),
            customClaudeCompatibleConfigured: compatibleBackendIsActive(.custom)
        ).masked(by: featureSettings.optionalFeatures())
    }

    /// Published mirror of `agentModeAvailabilityContext`. Consumers subscribe to this
    /// instead of listening for change notifications: `@Published` replays the current
    /// value on subscription, so observers constructed after a state change still
    /// initialize correctly, and duplicate emissions are filtered by value with
    /// `removeDuplicates()` rather than by guessing on the producer side whether a
    /// notification is "needed".
    private nonisolated let agentAvailabilityLock = OSAllocatedUnfairLock<AgentModelCatalog.AvailabilityContext>(initialState: .none)

    nonisolated var agentAvailabilitySnapshot: AgentModelCatalog.AvailabilityContext {
        agentAvailabilityLock.withLock { $0 }
    }

    @Published private(set) var agentAvailability: AgentModelCatalog.AvailabilityContext = .none {
        didSet {
            let latest = agentAvailability
            agentAvailabilityLock.withLock { $0 = latest }
        }
    }

    func refreshAgentAvailability() {
        let next = agentModeAvailabilityContext
        agentAvailabilityLock.withLock { $0 = next }
        guard next != agentAvailability else { return }
        agentAvailability = next
    }

    /// Refreshes the availability used by provider cards and model pickers. Launches
    /// still validate executable metadata independently.
    @discardableResult
    func refreshDirectCLIProviderConnectionState(afterProviderChange: Bool = false, forceDevinRefresh: Bool = true) async -> Bool {
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
        if afterProviderChange, let refresh = cliAvailabilityRefresh {
            await refresh.task.value
        }
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
        _ = await refreshCLIAvailability(forceDevinRefresh: forceDevinRefresh)
        return !Task.isCancelled && !hasPreparedForWindowClose
    }

    @Published private(set) var isCLIAvailabilityInitialized = false
    var cliAvailabilityRefresh: (task: Task<Bool, Never>, forced: Bool)?

    /// Async consumers can join startup before treating a cached absence as authoritative.
    func awaitInitialCLIAvailability() async throws {
        if !isCLIAvailabilityInitialized {
            _ = await refreshCLIAvailability()
        }
        try Task.checkCancellation()
        guard isCLIAvailabilityInitialized, !hasPreparedForWindowClose else {
            throw CancellationError()
        }
    }

    /// Returns whether this refresh also rebuilt the model list.
    func refreshCLIAvailability(forceDevinRefresh: Bool = false) async -> Bool {
        guard !Task.isCancelled, !hasPreparedForWindowClose else { return false }
        if let refresh = cliAvailabilityRefresh {
            let rebuilt = await refresh.task.value
            if forceDevinRefresh, !refresh.forced {
                let forcedRebuilt = await refreshCLIAvailability(forceDevinRefresh: true)
                return rebuilt || forcedRebuilt
            }
            return rebuilt
        }
        let standaloneOverride = isOn(.antigravity) ? antigravityCLIInstalledProvider?() : false
        let runtimeOverride = isOn(.antigravity) ? antigravityRuntimeInstalledProvider?() : false
        let devinOverride = isOn(.devin) ? devinRuntimeInstalledProvider?() : false
        let task = Task { [weak self] in
            guard !Task.isCancelled, self?.hasPreparedForWindowClose == false else {
                self?.cliAvailabilityRefresh = nil
                return false
            }
            let probe = Task.detached(priority: .userInitiated) { () -> (Bool, Bool, Bool)? in
                guard !Task.isCancelled else { return nil }
                let standalone = standaloneOverride ?? (AntigravityCLILocator.installedCommand() != nil)
                let runtime = runtimeOverride ?? (standalone || AntigravityRuntimeManager.installedRuntimeSync() != nil)
                guard !Task.isCancelled else { return nil }
                let devin = devinOverride ?? DevinRuntimeLocator.isInstalledSync(forceRefresh: forceDevinRefresh)
                return (standalone, runtime, devin)
            }
            let result = await withTaskCancellationHandler {
                await probe.value
            } onCancel: {
                probe.cancel()
            }
            guard let self else { return false }
            cliAvailabilityRefresh = nil
            guard !Task.isCancelled, !hasPreparedForWindowClose, let (standalone, runtime, devin) = result else { return false }
            let modelsChanged = standalone != isAntigravityCLIInstalled || devin != isDevinRuntimeInstalled
            applyCLIAvailability(standalone: standalone, runtime: runtime, devin: devin)
            if modelsChanged { rebuildAvailableModels() }
            if !isCLIAvailabilityInitialized { isCLIAvailabilityInitialized = true }
            return modelsChanged
        }
        cliAvailabilityRefresh = (task, forceDevinRefresh)
        return await task.value
    }

    var settingsCLIStatusRefresh: Task<Void, Never>?
    var claudeBinaryCheck: (id: UUID, previous: ClaudeCodeCLIStatus)?

    func cancelClaudeCLIStatusRefresh() {
        settingsCLIStatusRefresh?.cancel()
        settingsCLIStatusRefresh = nil
        if let claudeBinaryCheck, claudeCodeCLIStatus == .probing { setClaudeCodeCLIStatus(claudeBinaryCheck.previous) }
        claudeBinaryCheck = nil
        claudeAccountProbe.invalidate()
    }

    func refreshSettingsCLIStatus() {
        guard !hasPreparedForWindowClose, settingsCLIStatusRefresh == nil else { return }
        settingsCLIStatusRefresh = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { settingsCLIStatusRefresh = nil } }
            await loadCompatibleBackendState()
            guard !Task.isCancelled else { return }
            await refreshClaudeCodeBinaryStatus()
        }
    }

    func applyCLIAvailability(standalone antigravityCLIInstalled: Bool, runtime antigravityInstalled: Bool, devin devinInstalled: Bool) {
        if isAntigravityCLIInstalled != antigravityCLIInstalled {
            isAntigravityCLIInstalled = antigravityCLIInstalled
        }
        if isAntigravityRuntimeInstalled != antigravityInstalled {
            isAntigravityRuntimeInstalled = antigravityInstalled
        }
        if !antigravityInstalled {
            isAntigravityConnected = false
            antigravityModelsTask?.cancel()
            antigravityModelsTask = nil
        }
        if isDevinRuntimeInstalled != devinInstalled {
            isDevinRuntimeInstalled = devinInstalled
        }
        refreshDirectConnectedCLIProviders()
        refreshAgentAvailability()
    }

    func refreshDirectConnectedCLIProviders() {
        defer { onConnectionsChange?() }
        var providers: Set<AgentProviderKind> = []
        if isCodexConnected { providers.insert(.codexExec) }
        if isClaudeCodeConnected { providers.insert(.claudeCode) }
        if isOpenCodeConnected { providers.insert(.openCode) }
        if isCursorConnected { providers.insert(.cursor) }
        if isGrokBuildConnected { providers.insert(.grokBuild) }
        if isAntigravityConnected { providers.insert(.antigravity) }
        if isDevinRuntimeInstalled { providers.insert(.devin) }
        providers = providers.filter { isOn($0.optionalFeature) }
        guard providers != directConnectedCLIProviders else { return }
        directConnectedCLIProviders = providers
    }

    /// A start can read the snapshot before the next main queue turn.
    private func connectionFlagChanged(_ provider: AgentProviderKind) {
        cliConnectionRevisions[provider, default: 0] &+= 1
        let next = agentModeAvailabilityContext
        agentAvailabilityLock.withLock { $0 = next }
    }

    /// Safety net behind the explicit `refreshAgentAvailability()` calls: recompute
    /// whenever any published input of the availability context changes, so mutation
    /// paths without an explicit refresh still converge. The main-queue hop defers the
    /// recompute past `@Published`'s willSet emission, when the new value is readable.
    func installAgentAvailabilityObservers() {
        agentAvailabilityCancellable = Publishers.MergeMany([
            $isClaudeCodeConnected.map { _ in () }.eraseToAnyPublisher(),
            $isCodexConnected.map { _ in () }.eraseToAnyPublisher(),
            $isOpenCodeConnected.map { _ in () }.eraseToAnyPublisher(),
            $isCursorConnected.map { _ in () }.eraseToAnyPublisher(),
            $isGrokBuildConnected.map { _ in () }.eraseToAnyPublisher(),
            $isAntigravityRuntimeInstalled.map { _ in () }.eraseToAnyPublisher(),
            $isAntigravityConnected.map { _ in () }.eraseToAnyPublisher(),
            $isDevinRuntimeInstalled.map { _ in () }.eraseToAnyPublisher(),
            $claudeCodeCLIStatus.map { _ in () }.eraseToAnyPublisher(),
            $compatibleBackendConfigs.map { _ in () }.eraseToAnyPublisher(),
            $compatibleBackendSecretPresence.map { _ in () }.eraseToAnyPublisher(),
            $isContextBuilderProviderValidationComplete.map { _ in () }.eraseToAnyPublisher()
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.refreshDirectConnectedCLIProviders()
            self?.refreshAgentAvailability()
        }
    }

    /// Availability safe for restoring persisted Context Builder selections. A persisted
    /// "connected" bit is treated as configured-but-unverified until a current-process health
    /// check succeeds. Compatible backends are loaded from their actual config/secret state
    /// before the validation pass completes.
    var contextBuilderRestorationAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: isVerifiedContextBuilderProvider(.claudeCode) && isClaudeCodeConnected,
            codexAvailable: isVerifiedContextBuilderProvider(.codexExec) && isCodexConnected,
            openCodeAvailable: isVerifiedContextBuilderProvider(.openCode) && isOpenCodeConnected,
            cursorAvailable: isVerifiedContextBuilderProvider(.cursor) && isCursorConnected,
            grokBuildAvailable: isVerifiedContextBuilderProvider(.grokBuild) && isGrokBuildConnected,
            antigravityCLIAvailable: isAntigravityCLIInstalled,
            devinAvailable: isDevinRuntimeInstalled,
            zaiConfigured: compatibleBackendIsActive(.glmZAI),
            kimiConfigured: compatibleBackendIsActive(.kimi),
            customClaudeCompatibleConfigured: compatibleBackendIsActive(.custom)
        ).masked(by: featureSettings.optionalFeatures())
    }

    /// What a Context Builder run with this profile uses. Nil until the connected providers have
    /// been checked, or when none of them can run it.
    func contextBuilderSelection(for profile: AgentModelsSettingsProfile) -> AgentModelCatalog.NormalizedAgentSelection? {
        guard isContextBuilderProviderValidationComplete else { return nil }
        return ContextBuilderSelectionResolver.resolve(profile, availability: contextBuilderRestorationAvailabilityContext)
    }

    func contextBuilderTitle(for profile: AgentModelsSettingsProfile) -> String {
        guard isContextBuilderProviderValidationComplete else { return "Checking connected agents" }
        guard let selection = contextBuilderSelection(for: profile) else { return "None available" }
        let model = AgentModelCatalog.displayName(for: selection.modelRaw, agentKind: selection.agent, availability: agentModeAvailabilityContext)
        return "\(selection.agent.displayName) · \(model)"
    }

    func isVerifiedContextBuilderProvider(_ provider: AgentProviderKind) -> Bool {
        contextBuilderVerifiedCLIProviders.contains(provider)
    }

    func setContextBuilderProviderVerified(
        _ provider: AgentProviderKind,
        verified: Bool
    ) {
        var updated = contextBuilderVerifiedCLIProviders
        if verified {
            guard isOn(provider.optionalFeature) else { return }
            updated.insert(provider)
        } else {
            updated.remove(provider)
        }
        guard updated != contextBuilderVerifiedCLIProviders else { return }
        contextBuilderVerifiedCLIProviders = updated
    }

    /// Connected and switched on.
    func contextBuilderProviderIsConnected(_ provider: AgentProviderKind) -> Bool {
        guard isOn(provider.optionalFeature) else { return false }
        return switch provider {
        case .claudeCode:
            isClaudeCodeConnected
        case .codexExec:
            isCodexConnected
        case .openCode:
            isOpenCodeConnected
        case .cursor:
            isCursorConnected
        case .grokBuild:
            isGrokBuildConnected
        case .antigravity:
            isAntigravityRuntimeInstalled
        case .devin:
            isDevinRuntimeInstalled
        case .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            false
        }
    }

    func applyContextBuilderProviderValidationResult(
        _ verified: Bool,
        provider: AgentProviderKind
    ) {
        let isConnected = contextBuilderProviderIsConnected(provider)
        if verified, isConnected {
            setContextBuilderProviderVerified(provider, verified: true)
        } else if !isConnected || !isVerifiedContextBuilderProvider(provider) {
            // Preserve a newer successful manual/live verification that raced this startup check.
            setContextBuilderProviderVerified(provider, verified: false)
        }
    }

    var isCodexExecutableUnavailable: Bool {
        if case .executableUnavailable = codexConnectionPhase {
            return true
        }
        return false
    }

    var codexExecutableUnavailableMessage: String? {
        if case let .executableUnavailable(message) = codexConnectionPhase {
            return message
        }
        return nil
    }

    var codexAccountBusy: Bool {
        if codexManagedLoginFlow != nil || codexSessionFence.isLogoutInProgress { return true }
        return switch codexConnectionPhase {
        case .resolvingExecutable, .refreshingAuth, .testingAppServer, .loggingIn: true
        case .idle, .authRequired, .connected, .failed, .executableUnavailable: false
        }
    }

    var canAttemptCodexManagedLogin: Bool {
        !codexAccountBusy && !isCodexExecutableUnavailable
    }

    func installCLIConnectionObservers() {
        Publishers.MergeMany([
            NotificationCenter.default.publisher(for: .claudeCodeConnectionChanged).map { _ in AgentProviderKind.claudeCode },
            NotificationCenter.default.publisher(for: .codexConnectionChanged).map { _ in AgentProviderKind.codexExec },
            NotificationCenter.default.publisher(for: .openCodeConnectionChanged).map { _ in AgentProviderKind.openCode },
            NotificationCenter.default.publisher(for: .cursorConnectionChanged).map { _ in AgentProviderKind.cursor },
            NotificationCenter.default.publisher(for: .grokBuildConnectionChanged).map { _ in AgentProviderKind.grokBuild }
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] provider in
            guard let self else { return }
            // Another window may have connected a different account without changing the saved flag.
            cliConnectionRevisions[provider, default: 0] &+= 1
            reloadCLIConnectionFlagsFromDefaults()
            setContextBuilderProviderVerified(
                provider,
                verified: contextBuilderProviderIsConnected(provider)
            )
            guard isOn(provider.optionalFeature), provider == .codexExec else { return }
            if isCodexConnected {
                Task { [weak self] in
                    await self?.refreshManagedCodexAccountSnapshotIfConnected()
                }
            } else {
                applyAuthoritativeCodexDisconnectedState()
            }
        }
        .store(in: &cliConnectionCancellables)

        NotificationCenter.default.publisher(for: .claudeCodeDiscoveredModelsChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.isOn(.claudeCode) == true else { return }
                Task { [weak self] in await self?.updateAvailableModels() }
            }
            .store(in: &cliConnectionCancellables)
    }

    func applyAuthoritativeCodexDisconnectedState() {
        managedCodexAccount = nil
        codexConnectionPhase = .idle
        codexError = nil
        stopCodexModelsSubscription()
        availableCodexModels = []
    }

    func refreshManagedCodexAccountSnapshotIfConnected() async {
        guard isOn(.codex), isCodexConnected else { return }
        let publicationToken = codexSessionFence.capturePublicationToken()
        let account = await codexManagedAuthRecovery.managedAccountSnapshot()
        guard isOn(.codex), isCodexConnected,
              codexSessionFence.allowsAuthenticationPublication(publicationToken)
        else { return }
        managedCodexAccount = account
    }

    func reloadCLIConnectionFlagsFromDefaults() {
        let wasCursorConnected = isCursorConnected
        let wasGrokBuildConnected = isGrokBuildConnected
        isClaudeCodeConnected = UserDefaults.standard.bool(forKey: "ClaudeCodeConnected")
        if isClaudeCodeConnected {
            claudeCodeCLIStatus = .binaryPresent
        }
        isCodexConnected = UserDefaults.standard.bool(forKey: "CodexCLIConnected")
        if !isCodexConnected {
            managedCodexAccount = nil
        }
        isOpenCodeConnected = UserDefaults.standard.bool(forKey: "OpenCodeCLIConnected")
        isCursorConnected = UserDefaults.standard.bool(forKey: "CursorCLIConnected")
        isGrokBuildConnected = UserDefaults.standard.bool(forKey: "GrokBuildCLIConnected")
        if wasGrokBuildConnected != isGrokBuildConnected {
            if isOn(.grokBuild), isGrokBuildConnected {
                startGrokBuildModelsSubscriptionIfNeeded(workspacePath: nil)
            } else {
                stopGrokBuildModelsSubscription(clearModels: true)
            }
        }
        if wasCursorConnected != isCursorConnected {
            if isOn(.cursor), isCursorConnected {
                startCursorModelsSubscriptionIfNeeded(workspacePath: nil)
            } else {
                stopCursorModelsSubscription(clearModels: true)
            }
            Task { await updateAvailableModels() }
        }
    }

    func refreshClaudeCodeGLMAvailability() {
        ClaudeCodeGLMIntegration.setConfigured(hasStoredZAIKey)
        compatibleBackendSecretPresence[.glmZAI] = isOn(.glmZAI) ? hasStoredZAIKey : nil
        refreshAgentAvailability()
    }

    let aiQueriesService: AIQueriesService
    let keyManager: KeyManager
    let featureSettings: GlobalSettingsStore
    let endpointModelClient: (any RepoPromptFoundation.HTTPClient)?
    let cursorModelPollingService: CursorACPModelPollingService
    let antigravityRuntimeInstalledProvider: (@MainActor () -> Bool)?
    let antigravityCLIInstalledProvider: (@MainActor () -> Bool)?
    let devinRuntimeInstalledProvider: (@MainActor () -> Bool)?
    let codexModelPollingService: CodexModelPollingService
    let codexManagedAuthRecovery: any CodexManagedAuthRecovering
    let codexSessionFence: CodexManagedSessionFence
    let codexExecutablePreflight: @MainActor @Sendable (CLIProcessLogCollector?) async -> CodexProviderHelpers.CodexExecutableResolution
    let storedDataLoadBoundary: (@MainActor @Sendable () async -> Void)?
    let contextBuilderProviderValidationWillBegin: (@MainActor @Sendable () async -> Void)?
    var hasPreparedForWindowClose = false

    init(
        aiQueriesService: AIQueriesService,
        keyManager: KeyManager,
        loadStoredDataOnInit: Bool = true,
        claudeAccountProbe: ClaudeAccountProbe = ClaudeAccountProbe(),
        codexModelPollingService: CodexModelPollingService = .shared,
        cursorModelPollingService: CursorACPModelPollingService = .shared,
        codexManagedAuthRecovery: any CodexManagedAuthRecovering = CodexManagedAuthRecoveryService.shared,
        codexSessionFence: CodexManagedSessionFence? = nil,
        codexExecutablePreflight: @escaping @MainActor @Sendable (CLIProcessLogCollector?) async -> CodexProviderHelpers.CodexExecutableResolution = { collector in
            await CodexProviderHelpers.preflightCodexExecutable(logCollector: collector)
        },
        storedDataLoadBoundary: (@MainActor @Sendable () async -> Void)? = nil,
        contextBuilderProviderValidationWillBegin: (@MainActor @Sendable () async -> Void)? = nil,
        antigravityRuntimeInstalledProvider: (@MainActor () -> Bool)? = nil,
        antigravityCLIInstalledProvider: (@MainActor () -> Bool)? = nil,
        devinRuntimeInstalledProvider: (@MainActor () -> Bool)? = nil,
        featureSettings: GlobalSettingsStore? = nil,
        endpointModelClient: (any RepoPromptFoundation.HTTPClient)? = nil
    ) {
        self.aiQueriesService = aiQueriesService
        self.keyManager = keyManager
        self.featureSettings = featureSettings ?? .shared
        self.endpointModelClient = endpointModelClient
        self.antigravityRuntimeInstalledProvider = antigravityRuntimeInstalledProvider
        self.antigravityCLIInstalledProvider = antigravityCLIInstalledProvider
        self.devinRuntimeInstalledProvider = devinRuntimeInstalledProvider
        self.claudeAccountProbe = claudeAccountProbe
        self.codexModelPollingService = codexModelPollingService
        self.cursorModelPollingService = cursorModelPollingService
        self.codexManagedAuthRecovery = codexManagedAuthRecovery
        self.codexSessionFence = codexSessionFence ?? .shared
        self.codexExecutablePreflight = codexExecutablePreflight
        self.storedDataLoadBoundary = storedDataLoadBoundary
        self.contextBuilderProviderValidationWillBegin = contextBuilderProviderValidationWillBegin
        appliedProviders = providersOn
        installCLIConnectionObservers()
        installProviderSwitchObserver()
        installStoredKeyObserver()
        if antigravityCLIInstalledProvider != nil || antigravityRuntimeInstalledProvider != nil || devinRuntimeInstalledProvider != nil {
            let standalone = isOn(.antigravity) && (antigravityCLIInstalledProvider?() ?? false)
            let devin = isOn(.devin) && devinRuntimeInstalledProvider?() ?? false
            applyCLIAvailability(standalone: standalone, runtime: isOn(.antigravity) && (antigravityRuntimeInstalledProvider?() ?? standalone), devin: devin)
            if standalone || devin { rebuildAvailableModels() }
        }
        installAgentAvailabilityObservers()
        refreshAgentAvailability()
        let hasCompleteOverride = antigravityCLIInstalledProvider != nil && antigravityRuntimeInstalledProvider != nil && devinRuntimeInstalledProvider != nil
        isCLIAvailabilityInitialized = hasCompleteOverride
        if !loadStoredDataOnInit, !hasCompleteOverride {
            Task { [weak self] in _ = await self?.refreshCLIAvailability() }
        }
        if loadStoredDataOnInit {
            initialLoadTask = Task { [weak self] in
                _ = await self?.refreshCLIAvailability()
                await self?.loadStoredDataIfNeeded()
                await AgentOnboardingGate.waitForSetupIfNeeded()
                guard let self, !Task.isCancelled, !hasPreparedForWindowClose else { return }
                refreshDevinModels()
                if let devinModelsTask {
                    await devinModelsTask.value
                }
                await validateCachedContextBuilderProvidersIfNeeded()
            }
        }
    }

    /// A fresh independent runtime must not decide that a provider is disconnected before
    /// the normal settings load and cached-provider validation have had a chance to settle.
    /// The deadline bounds admission, not Keychain or a provider probe that is already running.
    func awaitInitialAgentProviderSettings(until deadline: ContinuousClock.Instant) async -> Bool {
        guard let initialLoadTask, !Task.isCancelled else { return false }
        let (completion, signal) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let ready = Task {
            await initialLoadTask.value
            signal.yield(!initialLoadTask.isCancelled)
            signal.finish()
        }
        let timer = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            signal.finish()
        }
        defer {
            ready.cancel()
            timer.cancel()
            signal.finish()
        }
        var events = completion.makeAsyncIterator()
        let completed = await events.next() == true && !Task.isCancelled && ContinuousClock.now < deadline
        if !completed { initialLoadTask.cancel() }
        return completed && hasLoadedStoredData && isContextBuilderProviderValidationComplete
    }

    // Leases keep the exact captured settings owner active. Closing a window releases its UI
    // ownership, but subscriptions remain active while a runtime holds a lease.
    private(set) var managedRuntimeLeaseCount = 0
    private nonisolated let closeRequested = OSAllocatedUnfairLock(initialState: false)
    nonisolated var windowCloseRequested: Bool {
        closeRequested.withLock { $0 }
    }

    var canAcquireManagedRuntimeLease: Bool {
        !hasPreparedForWindowClose
    }

    func retainForManagedRuntime() {
        precondition(!hasPreparedForWindowClose)
        managedRuntimeLeaseCount += 1
    }

    func releaseManagedRuntime() {
        guard managedRuntimeLeaseCount > 0 else { return }
        managedRuntimeLeaseCount -= 1
        if managedRuntimeLeaseCount == 0, windowCloseRequested { prepareForWindowClose() }
    }

    func prepareForWindowClose() {
        closeRequested.withLock { $0 = true }
        cancelSettingsLogin()
        guard managedRuntimeLeaseCount == 0, !hasPreparedForWindowClose else { return }
        hasPreparedForWindowClose = true
        cliAvailabilityRefresh?.task.cancel()
        settingsCLIStatusRefresh?.cancel()
        initialLoadTask?.cancel()
        initialLoadTask = nil
        antigravityModelsTask?.cancel()
        antigravityModelsTask = nil
        devinModelsTask?.cancel()
        devinModelsTask = nil
        openAIModelsTask?.cancel()
        openAIModelsTask = nil
        deepSeekModelsTask?.cancel()
        deepSeekModelsTask = nil
        fireworksModelsTask?.cancel()
        fireworksModelsTask = nil
        grokModelsTask?.cancel()
        grokModelsTask = nil
        groqModelsTask?.cancel()
        groqModelsTask = nil
        stopCodexModelsSubscription()
        openCodeModelsTask?.cancel()
        openCodeModelsTask = nil
        stopCursorModelsSubscription()
        stopGrokBuildModelsSubscription()
        azureModelsTask?.cancel()
        azureModelsTask = nil
        openRouterModelsTask?.cancel()
        openRouterModelsTask = nil
        customModelsTask?.cancel()
        customModelsTask = nil
        contextBuilderProviderValidationTask?.task.cancel()
        contextBuilderProviderValidationTask = nil
        cliConnectionCancellables.removeAll()
        agentAvailabilityCancellable?.cancel()
        agentAvailabilityCancellable = nil
    }

    deinit {
        initialLoadTask?.cancel()
        devinModelsTask?.cancel()
        openAIModelsTask?.cancel()
        deepSeekModelsTask?.cancel()
        fireworksModelsTask?.cancel()
        grokModelsTask?.cancel() // NEW
        groqModelsTask?.cancel()
        codexModelsTask?.cancel()
        openCodeModelsTask?.cancel()
        cursorModelsRefreshTask?.cancel()
        cursorModelsTask?.cancel()
        grokBuildModelsTask?.cancel()
        azureModelsTask?.cancel()
        openRouterModelsTask?.cancel()
        customModelsTask?.cancel()
        contextBuilderProviderValidationTask?.task.cancel()
    }

    // MARK: - Internal State Mutators (preserve private(set) encapsulation)

    func setAvailableAzureModels(_ models: [AzureOpenAIConfiguration.ModelDescriptor]) {
        availableAzureModels = models
    }

    func appendKeychainAccessDiagnostic(_ diagnostic: APIKeychainAccessDiagnostic) {
        keychainAccessDiagnostics.append(diagnostic)
    }

    func clearKeychainAccessDiagnostics() {
        keychainAccessDiagnostics.removeAll()
    }

    func setCustomEnabledModelSet(_ models: Set<String>) {
        customEnabledModelSet = models
    }

    func setAvailableModels(_ models: [AIModel]) {
        availableModels = models
    }

    func setClaudeCodeCLIStatus(_ status: ClaudeCodeCLIStatus) {
        claudeCodeCLIStatus = status
    }

    func setCodexConnectionPhase(_ phase: CodexConnectionPhase) {
        codexConnectionPhase = phase
    }

    func setCodexManagedLoginFlow(_ flow: CodexManagedLoginFlow?) {
        codexManagedLoginFlow = flow
    }

    func setManagedCodexAccount(_ account: CodexManagedAccount?) {
        managedCodexAccount = account
    }

    func setAvailableCodexModels(_ models: [CodexAppServerClient.RemoteModel]) {
        availableCodexModels = models
    }

    func setAvailableOpenCodeModelOptions(_ options: [AgentModelOption]) {
        availableOpenCodeModelOptions = options
    }

    func setAvailableCursorModelOptions(_ options: [AgentModelOption]) {
        availableCursorModelOptions = options
    }

    func setAvailableGrokBuildModelOptions(_ options: [AgentModelOption]) {
        availableGrokBuildModelOptions = options
    }

    func setIsAntigravityConnected(_ connected: Bool) {
        isAntigravityConnected = connected
    }

    func setIsTestingAntigravity(_ testing: Bool) {
        isTestingAntigravity = testing
    }

    func setAntigravityError(_ error: String?) {
        antigravityError = error
    }

    func setIsContextBuilderProviderValidationComplete(_ complete: Bool) {
        isContextBuilderProviderValidationComplete = complete
    }

    func setContextBuilderVerifiedCLIProviders(_ providers: Set<AgentProviderKind>) {
        contextBuilderVerifiedCLIProviders = providers
    }

    func setIsDiscoveringCursorModels(_ discovering: Bool) {
        isDiscoveringCursorModels = discovering
    }

    func setCursorModelDiscoveryMessage(_ message: String?) {
        cursorModelDiscoveryMessage = message
    }

    func setIsDiscoveringDevinModels(_ discovering: Bool) {
        isDiscoveringDevinModels = discovering
    }

    func setDevinModelDiscoveryMessage(_ message: String?) {
        devinModelDiscoveryMessage = message
    }

    func setCompatibleBackendLastTestResult(
        _ result: ClaudeCompatibleBackendTestResult?,
        for id: ClaudeCodeCompatibleBackendID
    ) {
        compatibleBackendLastTestResult[id] = result
    }
}

extension APISettingsViewModel {
    func oracleModelIsAvailable(_ model: AIModel) -> Bool {
        isProviderConfigured(for: model)
    }

    func isProviderConfigured(for model: AIModel) -> Bool {
        guard isOn(model.connectorFeature) else { return false }
        switch model.providerType {
        case .anthropic:
            return isAnthropicKeyValid
        case .openAI:
            return isOpenAIKeyValid
        case .gemini:
            return isGeminiKeyValid
        case .azure:
            return isAzureKeyValid
        case .openRouter:
            return isOpenRouterKeyValid
        case .ollama:
            return isOllamaURLValid && isOllamaModelValid
        case .deepseek:
            return isDeepSeekKeyValid
        case .fireworks:
            return isFireworksKeyValid
        case .customProvider:
            return isCustomProviderValid
        case .grok:
            return isGrokKeyValid
        case .groq:
            return isGroqKeyValid
        case .zAI:
            return isZaiKeyValid
        case .claudeCode:
            if let backendID = ClaudeCodeAIModelCatalog.compatibleBackendID(for: model) {
                return compatibleBackendIsActive(backendID)
            }
            return isClaudeCodeConnected
        case .codex:
            return isCodexConnected
        case .openCode:
            return isOpenCodeConnected
        case .cursor:
            return isCursorConnected
        case .grokBuild:
            return isGrokBuildConnected
        case .antigravity:
            return isAntigravityCLIInstalled
                && ACPAIModelCatalog.antigravityModelOption(for: model.modelName) != nil
        case .devin:
            return isDevinRuntimeInstalled
        }
    }
}
