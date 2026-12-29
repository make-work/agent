import enum MCP.Value
import RepoPromptACPProviders
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

@MainActor
final class AgentModelDefaultsTests: XCTestCase {
    func testStartSeesConnectionChangesWithoutWaitingForTheMainQueue() {
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        defer { settings.prepareForWindowClose() }

        let published = settings.agentAvailability
        let direct = settings.directConnectedCLIProviders
        settings.isOpenCodeConnected = false
        XCTAssertFalse(settings.agentAvailabilitySnapshot.openCodeAvailable)
        settings.isOpenCodeConnected = true
        XCTAssertTrue(settings.agentAvailabilitySnapshot.openCodeAvailable)
        settings.isCursorConnected.toggle()
        XCTAssertEqual(settings.agentAvailability, published)
        XCTAssertEqual(settings.directConnectedCLIProviders, direct)
        settings.isOpenCodeConnected = false
        XCTAssertFalse(settings.agentAvailabilitySnapshot.openCodeAvailable)
        XCTAssertEqual(settings.agentAvailability, published)
        XCTAssertEqual(settings.directConnectedCLIProviders, direct)
    }

    func testInstalledAntigravityIsAvailableBeforeConnectionVerification() async {
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        var runtimeInstalled = true
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { runtimeInstalled },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
        defer { settings.prepareForWindowClose() }

        XCTAssertEqual(settings.antigravitySetupStatus, .installed)
        XCTAssertTrue(settings.agentModeAvailabilityContext.antigravityAvailable)
        XCTAssertFalse(settings.directConnectedCLIProviders.contains(.antigravity))

        runtimeInstalled = false
        await settings.refreshDirectCLIProviderConnectionState()

        XCTAssertEqual(settings.antigravitySetupStatus, .notInstalled)
        XCTAssertFalse(settings.agentModeAvailabilityContext.antigravityAvailable)
    }

    func testRestoringSavedAntigravityDiscoveryRequiresStandaloneCLI() async {
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .antigravity)
        defer { registry.test_reset(providerID: .antigravity) }
        let model = "fixture-discovery-model"
        _ = registry.updateDiscoveredModels(.init(
            options: [.init(rawValue: model, displayName: model, description: nil, isDefault: true)],
            currentModelRaw: model
        ), for: .antigravity)
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        var standaloneInstalled = true
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { true },
            antigravityCLIInstalledProvider: { standaloneInstalled },
            devinRuntimeInstalledProvider: { false }
        )
        defer { settings.prepareForWindowClose() }

        func restoredSelection() -> AgentModelCatalog.NormalizedAgentSelection? {
            ContextBuilderSelectionResolver.resolve(
                persistedAgentRaw: AgentProviderKind.antigravity.rawValue,
                persistedModelRaw: model,
                availability: settings.contextBuilderRestorationAvailabilityContext
            )
        }

        XCTAssertEqual(restoredSelection(), .init(agent: .antigravity, modelRaw: model))
        XCTAssertTrue(settings.agentAvailability.antigravityCLIAvailable)
        standaloneInstalled = false
        await settings.refreshDirectCLIProviderConnectionState()

        XCTAssertNil(restoredSelection())
        XCTAssertFalse(settings.agentAvailability.antigravityCLIAvailable)
        XCTAssertTrue(settings.agentAvailability.antigravityAvailable)
    }

    func testStandaloneAvailabilityReadsOnlyProbeOnExplicitRefresh() async {
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .antigravity)
        defer { registry.test_reset(providerID: .antigravity) }
        let raw = "fixture-availability-model"
        _ = registry.updateDiscoveredModels(.init(
            options: [.init(rawValue: raw, displayName: raw, description: nil, isDefault: true)],
            currentModelRaw: raw
        ), for: .antigravity)
        let antigravity = AIModel.antigravityCustom(name: raw)
        let devin = AIModel.devinCustom(name: "fixture-devin-model")
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        var standaloneInstalled = true
        var probes = 0
        var devinProbes = 0
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { true },
            antigravityCLIInstalledProvider: {
                probes += 1
                return standaloneInstalled
            },
            devinRuntimeInstalledProvider: {
                devinProbes += 1
                return standaloneInstalled
            }
        )
        let prompt = PromptViewModel(
            fileManager: WorkspaceFilesViewModel(), apiSettingsViewModel: settings, windowID: -1932,
            settingsManager: WindowSettingsManager(windowID: -1932), refreshAvailableModelsOnInit: false
        )
        defer {
            prompt.cancelInitialModelRefreshForWindowClose()
            settings.prepareForWindowClose()
        }

        let startupProbes = probes
        let startupDevinProbes = devinProbes
        standaloneInstalled = false
        for _ in 0 ..< 10 {
            XCTAssertTrue(settings.isAntigravityCLIInstalled)
            XCTAssertTrue(settings.agentModeAvailabilityContext.devinAvailable)
            XCTAssertTrue(prompt.mcpOracleIsProviderConfigured(for: antigravity))
            XCTAssertTrue(prompt.mcpOracleIsProviderConfigured(for: devin))
        }
        XCTAssertEqual(probes, startupProbes)
        XCTAssertEqual(devinProbes, startupDevinProbes)

        await settings.refreshDirectCLIProviderConnectionState()
        XCTAssertFalse(settings.isAntigravityCLIInstalled)
        XCTAssertTrue(settings.agentModeAvailabilityContext.antigravityAvailable)
        XCTAssertFalse(settings.agentModeAvailabilityContext.devinAvailable)
        XCTAssertFalse(prompt.mcpOracleIsProviderConfigured(for: antigravity))
        XCTAssertFalse(prompt.mcpOracleIsProviderConfigured(for: devin))
        XCTAssertEqual(probes, startupProbes + 1)
        XCTAssertEqual(devinProbes, startupDevinProbes + 1)

        standaloneInstalled = true
        await settings.refreshDirectCLIProviderConnectionState()
        XCTAssertTrue(settings.isAntigravityCLIInstalled)
        XCTAssertTrue(prompt.mcpOracleIsProviderConfigured(for: antigravity))
        XCTAssertEqual(probes, startupProbes + 2)
        XCTAssertEqual(devinProbes, startupDevinProbes + 2)

        let cancelled = Task { await settings.refreshDirectCLIProviderConnectionState(afterProviderChange: true) }
        cancelled.cancel()
        let didRefreshAfterCancellation = await cancelled.value
        XCTAssertFalse(didRefreshAfterCancellation)
        settings.prepareForWindowClose()
        let didRefreshAfterClose = await settings.refreshDirectCLIProviderConnectionState()
        XCTAssertFalse(didRefreshAfterClose)
        XCTAssertEqual(probes, startupProbes + 2)
        XCTAssertEqual(devinProbes, startupDevinProbes + 2)
    }

    func testModelRefreshUpdatesStandaloneAndRuntimeAvailabilityTogether() async {
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .antigravity)
        defer { registry.test_reset(providerID: .antigravity) }
        let raw = "fixture-standalone-model"
        _ = registry.updateDiscoveredModels(.init(
            options: [.init(rawValue: raw, displayName: raw, description: nil, isDefault: true)],
            currentModelRaw: raw
        ), for: .antigravity)
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        var standaloneInstalled = false
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { standaloneInstalled },
            antigravityCLIInstalledProvider: { standaloneInstalled },
            devinRuntimeInstalledProvider: { false }
        )
        defer { settings.prepareForWindowClose() }

        standaloneInstalled = true
        await settings.updateAvailableModels()
        XCTAssertTrue(settings.isAntigravityCLIInstalled)
        XCTAssertTrue(settings.agentAvailability.antigravityAvailable)
        XCTAssertEqual(settings.antigravitySetupStatus, .installed)
        XCTAssertTrue(settings.availableModels.contains(.antigravityCustom(name: raw)))

        standaloneInstalled = false
        await settings.updateAvailableModels()
        XCTAssertFalse(settings.isAntigravityCLIInstalled)
        XCTAssertFalse(settings.agentAvailability.antigravityAvailable)
        XCTAssertEqual(settings.antigravitySetupStatus, .notInstalled)
        XCTAssertFalse(settings.availableModels.contains { $0.providerType == .antigravity })
    }

    /// The provider filter lost its screen, so a saved one must not steer anything any more.
    func testSavedProviderFilterDoesNotNarrowDefaultsAndPinsKeepModelAndEffort() throws {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .openCode)
        defer { registry.test_reset(providerID: .openCode) }
        let pinnedModel = "fixture/pinned-model"
        XCTAssertTrue(registry.updateDiscoveredModels(.init(
            options: [.init(rawValue: pinnedModel, displayName: "Pinned model", description: nil, isDefault: false)],
            currentModelRaw: pinnedModel
        ), for: .openCode))
        let availability = AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: true, codexAvailable: true, openCodeAvailable: true, cursorAvailable: true
        )
        let effort = ACPModelParameterSelection(
            providerID: .openCode, baseModelRaw: pinnedModel, kind: .thinking, configID: "effort", valueRaw: "high"
        )
        let pins = [
            "engineer": AgentModelSelectionID(agentRaw: AgentProviderKind.openCode.rawValue, modelRaw: pinnedModel).rawValue,
            "pair": AgentModelSelectionID(agentRaw: AgentProviderKind.codexExec.rawValue, modelRaw: AgentModel.gpt56SolLow.rawValue).rawValue
        ]

        for filter in [nil, ["claudeCode"]] {
            let label = filter?.joined() ?? "no filter"
            let fixture = try makeFixture(globalDefaults: GlobalDefaults(recommendationProviderFilterRaw: filter))
            defer { fixture.apiSettings.prepareForWindowClose() }
            let store = fixture.store
            XCTAssertEqual(store.globalDefaults.recommendationProviderFilterRaw, filter, label)

            let defaults = MCPAgentRoleDefaultsService.resolutions(availability: availability, settingsStore: store)
            XCTAssertEqual(
                Dictionary(uniqueKeysWithValues: defaults.map { ($0.role, $0.effective.agent) }),
                [.explore: .codexExec, .engineer: .codexExec, .pair: .codexExec, .design: .claudeCode],
                label
            )
            XCTAssertEqual(ContextBuilderExecutionService.discoverySelection(
                availability: availability, workspaceID: nil, settingsManager: store
            )?.agent, .codexExec, label)

            store.setGlobalAgentModelsProfile(
                AgentModelsSettingsProfile(mcpAgentRoleOverrides: pins, mcpAgentRoleModelParameters: ["engineer": [effort]]),
                contextBuilderWriteIntent: .preserveExistingOwnership
            )
            let pinned = MCPAgentRoleDefaultsService.resolutions(availability: availability, settingsStore: store)
            for (role, pin) in pins {
                let resolution = try XCTUnwrap(pinned.first { $0.role.rawValue == role }, label)
                XCTAssertEqual(resolution.selectionID.rawValue, pin, "\(label), \(role)")
                XCTAssertEqual(resolution.modelParameters, role == "engineer" ? [effort] : [], "\(label), \(role)")
            }
            XCTAssertEqual(store.globalDefaults.recommendationProviderFilterRaw, filter, "\(label): the saved value stays")
        }
    }

    func testRuntimeOwnedRolePinsFollowAvailability() throws {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        let providers: [(id: ACPProviderID, agent: AgentProviderKind)] = [
            (.antigravity, .antigravity), (.devin, .devin)
        ]
        for provider in providers {
            registry.test_reset(providerID: provider.id)
        }
        defer {
            for provider in providers {
                registry.test_reset(providerID: provider.id)
            }
        }
        for provider in providers {
            let model = AgentModelOption(
                rawValue: "test-\(provider.agent.rawValue)-pinned", displayName: "Pinned model", description: nil, isDefault: false
            )
            XCTAssertTrue(registry.updateDiscoveredModels(
                .init(options: [model], currentModelRaw: model.rawValue), for: provider.id
            ))
            let pin = AgentModelSelectionID(agentRaw: provider.agent.rawValue, modelRaw: model.rawValue).rawValue
            for available in [true, false] {
                let name = "\(provider.agent.rawValue) available=\(available)"
                let context = AgentModelCatalog.AvailabilityContext(
                    claudeCodeAvailable: false,
                    codexAvailable: true,
                    openCodeAvailable: false,
                    antigravityAvailable: provider.agent == .antigravity && available,
                    devinAvailable: provider.agent == .devin && available
                )
                let resolution = try XCTUnwrap(MCPAgentRoleDefaultsService.effectiveSelection(
                    for: .pair,
                    availability: context,
                    settingsStore: AgentModelsProfileRoleDefaultsStore(overrides: ["pair": pin])
                ), name)
                XCTAssertEqual(
                    resolution.selectionID.rawValue,
                    available ? pin : AgentModelSelectionID(
                        agentRaw: resolution.recommended.agent.rawValue, modelRaw: resolution.recommended.modelRaw
                    ).rawValue,
                    "\(name): an executable pin must stay in effect"
                )
                XCTAssertEqual(resolution.overrideUnavailable, !available, "\(name): unavailable pins must remain flagged")
            }
        }
    }

    /// Project text goes to the provider that runs, so Settings must name that one.
    func testSettingsShowOnlyTheContextBuilderProviderThatRunsForAnUnconfiguredProfile() throws {
        let fixture = try makeFixture()
        defer { fixture.apiSettings.prepareForWindowClose() }
        fixture.apiSettings.isClaudeCodeConnected = true
        fixture.apiSettings.isCodexConnected = true
        fixture.apiSettings.isCursorConnected = false
        fixture.apiSettings.isGrokBuildConnected = false
        let prompt = PromptViewModel(
            fileManager: WorkspaceFilesViewModel(), apiSettingsViewModel: fixture.apiSettings, windowID: -1933,
            settingsManager: WindowSettingsManager(windowID: -1933, store: fixture.store), refreshAvailableModelsOnInit: false
        )
        defer { prompt.cancelInitialModelRefreshForWindowClose() }
        XCTAssertEqual(prompt.contextBuilderTitle, "Checking connected agents")

        fixture.apiSettings.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode, .codexExec])
        let settings = AgentModelsSettingsViewModel(
            apiSettingsVM: fixture.apiSettings,
            settingsManager: fixture.store,
            settingsStore: fixture.store,
            notificationCenter: NotificationCenter()
        )
        XCTAssertNil(settings.profileSnapshot.contextBuilderAgentRaw)

        func selectionForRun() -> AgentModelCatalog.NormalizedAgentSelection? {
            ContextBuilderExecutionService.discoverySelection(
                availability: fixture.apiSettings.contextBuilderRestorationAvailabilityContext,
                workspaceID: nil,
                settingsManager: fixture.store
            )
        }
        let used = try XCTUnwrap(selectionForRun())
        XCTAssertEqual(settings.selectedContextBuilderSelection, used)
        XCTAssertEqual(prompt.contextBuilderTitle, settings.selectedContextBuilderTitle)
        XCTAssertTrue(prompt.contextBuilderTitle.hasPrefix(used.agent.displayName), prompt.contextBuilderTitle)

        // Once the last provider is gone a run is refused, so no summary may keep naming one.
        fixture.apiSettings.isClaudeCodeConnected = false
        fixture.apiSettings.isCodexConnected = false
        XCTAssertNil(selectionForRun())
        XCTAssertNil(settings.selectedContextBuilderSelection)
        XCTAssertEqual(settings.selectedContextBuilderTitle, "None available")
        XCTAssertEqual(prompt.contextBuilderTitle, "None available")
    }

    /// Clearing a saved Claude model uses Claude's catalog default without persisting it,
    /// both immediately and after a fresh-store reload.
    func testContextBuilderModelClearKeepsSettingsAndRuntimeProviderInAgreement() async throws {
        let fixture = try makeFixture()
        defer { fixture.apiSettings.prepareForWindowClose() }
        fixture.apiSettings.isClaudeCodeConnected = true
        fixture.apiSettings.isCodexConnected = true
        fixture.apiSettings.isCursorConnected = false
        fixture.apiSettings.isGrokBuildConnected = false
        fixture.apiSettings.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode, .codexExec])
        let claudeRaw = AgentProviderKind.claudeCode.rawValue
        fixture.store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(
                contextBuilderAgentRaw: claudeRaw,
                contextBuilderModelsByAgent: [claudeRaw: AgentModel.claudeSonnet.rawValue]
            ),
            contextBuilderWriteIntent: .userInitiated
        )
        func runtimeSelection(from store: GlobalSettingsStore) -> AgentModelCatalog.NormalizedAgentSelection? {
            let profile = store.effectiveAgentModelsProfile(workspaceID: nil)
            let agentRaw = profile.contextBuilderAgentRaw
            return ContextBuilderSelectionResolver.resolve(
                persistedAgentRaw: agentRaw,
                persistedModelRaw: agentRaw.flatMap { profile.contextBuilderModelsByAgent?[$0] },
                availability: fixture.apiSettings.contextBuilderRestorationAvailabilityContext
            )
        }
        XCTAssertEqual(
            runtimeSelection(from: fixture.store),
            AgentModelCatalog.NormalizedAgentSelection(agent: .claudeCode, modelRaw: AgentModel.claudeSonnet.rawValue),
            "Precondition: runtime accepts the saved, available Claude/Sonnet pair"
        )
        XCTAssertEqual(fixture.store.globalDefaults.didUserSetDiscoverAgentDefaults, true)

        let clear = try await AppSettingsMCPService(store: fixture.store).handleForTesting([
            "op": .string("set"),
            "key": .string("context_builder.model"),
            "value": .null
        ])
        XCTAssertEqual(clear.objectValue?["changed"]?.boolValue, true)
        XCTAssertEqual(clear.objectValue?["applied"]?.boolValue, true)
        XCTAssertNil(clear.objectValue?["persistence_blocked"])

        func assertClearedSelection(in store: GlobalSettingsStore, phase: String) async throws {
            let settings = AgentModelsSettingsViewModel(
                apiSettingsVM: fixture.apiSettings,
                workspaceID: nil,
                settingsManager: store,
                settingsStore: store,
                notificationCenter: NotificationCenter()
            )
            let runtime = try XCTUnwrap(runtimeSelection(from: store), phase)
            XCTAssertEqual(settings.selectedContextBuilderSelection?.agent, .claudeCode, phase)
            XCTAssertEqual(runtime.agent, .claudeCode, "\(phase): a clear must keep the saved provider")
            XCTAssertEqual(runtime, settings.selectedContextBuilderSelection, "\(phase): Settings and runtime must use the same normalized default")
            let profile = store.globalAgentModelsProfile()
            XCTAssertEqual(profile.contextBuilderAgentRaw, claudeRaw, phase)
            XCTAssertNil(profile.contextBuilderModelsByAgent?[claudeRaw], "\(phase): the synthesized default must not be saved")
            XCTAssertEqual(store.globalDefaults.didUserSetDiscoverAgentDefaults, true, phase)
            let get = try await AppSettingsMCPService(store: store).handleForTesting([
                "op": .string("get"),
                "keys": .array([.string("context_builder.model")])
            ])
            XCTAssertEqual(get.objectValue?["values"]?.objectValue?["context_builder.model"], .null, phase)
        }
        try await assertClearedSelection(in: fixture.store, phase: "after clear")
        let reloaded = GlobalSettingsStore(
            defaults: fixture.defaults,
            fileStore: GlobalSettingsFileStore(fileURL: fixture.fileURL)
        )
        try await assertClearedSelection(in: reloaded, phase: "after reload")
    }

    /// Nothing seeds a saved choice at launch, so headless discovery must follow the connected provider.
    func testHeadlessDiscoveryFollowsConnectedProviderWithoutSavedDefault() throws {
        let fixture = try makeFixture()
        defer { fixture.apiSettings.prepareForWindowClose() }
        fixture.apiSettings.isCursorConnected = false
        fixture.apiSettings.isGrokBuildConnected = false

        for provider in [AgentProviderKind.claudeCode, .codexExec] {
            fixture.apiSettings.isClaudeCodeConnected = provider == .claudeCode
            fixture.apiSettings.isCodexConnected = provider == .codexExec
            fixture.apiSettings.test_completeContextBuilderProviderValidation(verifiedProviders: [provider])

            let selection = ContextBuilderExecutionService.discoverySelection(
                availability: fixture.apiSettings.contextBuilderRestorationAvailabilityContext,
                workspaceID: nil,
                settingsManager: fixture.store
            )

            XCTAssertEqual(selection?.agent, provider)
            XCTAssertNil(
                fixture.store.effectiveAgentModelsProfile(workspaceID: nil).contextBuilderAgentRaw,
                "Discovery must not save the fallback choice"
            )
        }
    }

    func testContextBuilderResolverKeepsSavedProviderDefaultBeforeFallback() throws {
        let invalidModel = "not-a-claude-model"
        let available = AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: true, codexAvailable: true, openCodeAvailable: false
        )
        let codexOnly = AgentModelCatalog.AvailabilityContext(
            claudeCodeAvailable: false, codexAvailable: true, openCodeAvailable: false
        )
        XCTAssertFalse(AgentModelCatalog.isValid(rawModel: invalidModel, for: .claudeCode, availability: available))
        let scenarios: [(
            name: String, model: String?, availability: AgentModelCatalog.AvailabilityContext, expectedAgent: AgentProviderKind
        )] = [
            ("saved Claude default is kept", nil, available, .claudeCode),
            ("invalid nonempty Claude model keeps fallback", invalidModel, available, .codexExec),
            ("unavailable Claude default keeps fallback", nil, codexOnly, .codexExec)
        ]
        for scenario in scenarios {
            let selection = try XCTUnwrap(ContextBuilderSelectionResolver.resolve(
                persistedAgentRaw: AgentProviderKind.claudeCode.rawValue,
                persistedModelRaw: scenario.model,
                availability: scenario.availability
            ), scenario.name)
            XCTAssertEqual(selection.agent, scenario.expectedAgent, scenario.name)
        }
    }

    func testChooserGuidanceFollowsWholeProfileAndSkipsUnrelatedAllowanceReads() async throws {
        let fixture = try makeFixture()
        defer { fixture.apiSettings.prepareForWindowClose() }
        let store = fixture.store, id = UUID()
        store.setGlobalAgentModelsProfile(.init(modelGuidance: "Shared"), contextBuilderWriteIntent: .preserveExistingOwnership)
        store.copyAgentModelsProfile(from: .global, to: .workspace(id))
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: fixture.apiSettings, workspaceID: id, settingsStore: store, notificationCenter: NotificationCenter())
        XCTAssertTrue(editor.saveModelGuidance("Local", scope: .workspace(id), baseline: "Shared"))
        XCTAssertFalse(editor.saveModelGuidance("Stale", scope: .workspace(id), baseline: "Shared"))
        XCTAssertEqual(store.globalAgentModelsProfile().modelGuidance, "Shared")
        await store.settleDeferredProfileSavesForTermination()
        let fresh = GlobalSettingsStore(defaults: fixture.defaults, fileStore: GlobalSettingsFileStore(fileURL: fixture.fileURL))
        var reads = 0
        func roles(_ chooser: GlobalSettingsStore?, codex: Bool, reading: String? = nil) async throws -> [String: Value] {
            let result = try await AgentManageMCPToolService.listAgents(
                availability: .init(claudeCodeAvailable: true, codexAvailable: codex, openCodeAvailable: false),
                workspaceID: id, openCodeWorkspacePath: nil, rolesOnly: true, restrictedDiscovery: true,
                chooserSettings: chooser, codexAllowance: {
                    reads += 1
                    return reading
                }
            )
            return try XCTUnwrap(result.objectValue)
        }
        let external = try await roles(nil, codex: true)
        XCTAssertEqual(Set(external.keys), ["task_labels"])
        let claude = try await roles(fresh, codex: false)
        XCTAssertEqual(claude["model_guidance"], .string("Local"))
        XCTAssertEqual(reads, 0)
        let unknown = try await roles(fresh, codex: true)
        XCTAssertNil(unknown["codex_allowance"])
        let available = try await roles(fresh, codex: true, reading: "62% left")
        XCTAssertEqual(available["codex_allowance"], .string("62% left"))
        XCTAssertNil(available["agents"])
        XCTAssertEqual(reads, 2)
    }

    func testExploreCopyIsExplicitCompatibleAndNotALink() async throws {
        let fixture = try makeFixture()
        let api = fixture.apiSettings
        defer { api.prepareForWindowClose() }
        api.isCodexConnected = true
        api.isClaudeCodeConnected = true
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
        let initial = AgentModelsSettingsProfile(contextBuilderAgentRaw: "claudeCode", contextBuilderModelsByAgent: ["claudeCode": "sonnet"])
        fixture.store.setGlobalAgentModelsProfile(initial, contextBuilderWriteIntent: .userInitiated)
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, settingsStore: fixture.store)
        XCTAssertNil(editor.transferableExplore, "Codex is not verified for Context Builder yet")
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode, .codexExec])
        let role = try XCTUnwrap(editor.transferableExplore)
        XCTAssertEqual(fixture.store.globalAgentModelsProfile(), initial)
        editor.useExploreForBoth(role, scope: .global)
        editor.setRoleDefaultSelection(.init(agent: .claudeCode, modelRaw: "sonnet"), for: .explore)
        let profile = fixture.store.globalAgentModelsProfile()
        XCTAssertEqual(profile.contextBuilderAgentRaw, "codexExec")
        XCTAssertEqual(profile.contextBuilderModelsByAgent?["codexExec"], role.effective.modelRaw)
        XCTAssertEqual(profile.mcpAgentRoleOverrides?["explore"], "claudeCode:sonnet")
        await fixture.store.settleDeferredProfileSavesForTermination()
    }

    private func makeFixture(globalDefaults: GlobalDefaults? = nil) throws -> (
        store: GlobalSettingsStore,
        apiSettings: APISettingsViewModel,
        defaults: UserDefaults,
        fileURL: URL
    ) {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentModelDefaultsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: temp)
        }

        let suiteName = "AgentModelDefaultsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let fileURL = temp.appendingPathComponent("Settings/globalSettings.json")
        if let globalDefaults {
            try GlobalSettingsFileStore(fileURL: fileURL).save(GlobalSettingsDocument(globalDefaults: globalDefaults))
        }
        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: fileURL)
        )
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        return (store, apiSettings, defaults, fileURL)
    }
}
