import AppKit
import enum MCP.Value
import RepoPromptACPProviders
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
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
        XCTAssertEqual(editor.modelGuidanceDraft, "Shared")
        editor.modelGuidanceDraft = "Local"
        XCTAssertTrue(editor.saveModelGuidanceDraft())
        XCTAssertFalse(editor.saveModelGuidanceDraft())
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

        let reopened = AgentModelsSettingsViewModel(apiSettingsVM: fixture.apiSettings, workspaceID: id, settingsStore: fresh)
        XCTAssertEqual(reopened.modelGuidanceDraft, "Local")
        XCTAssertTrue(reopened.restoreDefaultModelGuidance())
        XCTAssertEqual(reopened.modelGuidanceDraft, "Use the most appropriate model for the task.")
        let restored = try await roles(fresh, codex: false)
        XCTAssertEqual(restored["model_guidance"], .string("Use the most appropriate model for the task."))
        XCTAssertEqual(reads, 2)
        await fresh.settleDeferredProfileSavesForTermination()
        let afterRestore = GlobalSettingsStore(defaults: fixture.defaults, fileStore: GlobalSettingsFileStore(fileURL: fixture.fileURL))
        XCTAssertNil(afterRestore.workspaceAgentModelsProfile(for: id)?.modelGuidance)
        XCTAssertEqual(afterRestore.globalAgentModelsProfile().modelGuidance, "Shared")
        let afterRestart = try await roles(afterRestore, codex: false)
        XCTAssertEqual(afterRestart["model_guidance"], restored["model_guidance"])
    }

    func testModelGuidanceEditorSavesMeaningfulChangesAndRestoresGlobalDefaultImmediately() async throws {
        let fixture = try makeFixture()
        defer { fixture.apiSettings.prepareForWindowClose() }
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: fixture.apiSettings, settingsStore: fixture.store)
        let original = fixture.store.globalAgentModelsProfile()
        XCTAssertEqual(editor.modelGuidanceDraft, "Use the most appropriate model for the task.")
        XCTAssertFalse(editor.isModelGuidanceDraftDirty)
        XCTAssertFalse(editor.canRestoreDefaultModelGuidance)
        editor.modelGuidanceDraft += " \n"
        XCTAssertFalse(editor.saveModelGuidanceDraft())
        editor.modelGuidanceDraft = "  Keep names short.\nExplain tradeoffs.  "
        XCTAssertTrue(editor.isModelGuidanceDraftDirty)
        XCTAssertEqual(fixture.store.globalAgentModelsProfile(), original)
        XCTAssertTrue(editor.saveModelGuidanceDraft())
        XCTAssertEqual(editor.modelGuidanceDraft, "Keep names short.\nExplain tradeoffs.")
        XCTAssertFalse(editor.isModelGuidanceDraftDirty)
        XCTAssertTrue(editor.canRestoreDefaultModelGuidance)
        await fixture.store.settleDeferredProfileSavesForTermination()
        let saved = GlobalSettingsStore(defaults: fixture.defaults, fileStore: GlobalSettingsFileStore(fileURL: fixture.fileURL))
        let reopened = AgentModelsSettingsViewModel(apiSettingsVM: fixture.apiSettings, settingsStore: saved)
        XCTAssertEqual(reopened.modelGuidanceDraft, editor.modelGuidanceDraft)
        reopened.modelGuidanceDraft = "Discard this unsaved edit"
        XCTAssertTrue(reopened.restoreDefaultModelGuidance())
        XCTAssertEqual(saved.globalAgentModelsProfile(), original)
        XCTAssertEqual(reopened.modelGuidanceDraft, AgentModelsSettingsProfile.starterGuidance)
        XCTAssertFalse(reopened.canRestoreDefaultModelGuidance)
        XCTAssertFalse(reopened.saveModelGuidanceDraft())
        await saved.settleDeferredProfileSavesForTermination()
        XCTAssertTrue(saved.reloadFromDisk())
        XCTAssertNil(saved.globalAgentModelsProfile().modelGuidance)
    }

    func testModelGuidanceRefusesStaleSaveAndRestoreUntilExplicitReload() throws {
        let fixture = try makeFixture()
        defer { fixture.apiSettings.prepareForWindowClose() }
        let store = fixture.store, id = UUID()
        store.setGlobalAgentModelsProfile(.init(modelGuidance: "Original"), contextBuilderWriteIntent: .preserveExistingOwnership)
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: fixture.apiSettings, workspaceID: id, settingsStore: store, notificationCenter: NotificationCenter())
        editor.modelGuidanceDraft = "My draft"
        store.setGlobalAgentModelsProfile(.init(modelGuidance: "Other window"), contextBuilderWriteIntent: .preserveExistingOwnership)
        XCTAssertFalse(editor.saveModelGuidanceDraft(), "The other window changed the store before notification delivery")
        XCTAssertTrue(editor.modelGuidanceHasConflict)
        XCTAssertEqual(editor.modelGuidanceDraft, "My draft")
        XCTAssertFalse(editor.restoreDefaultModelGuidance())
        XCTAssertEqual(store.globalAgentModelsProfile().modelGuidance, "Other window")
        editor.reloadModelGuidanceDraft()
        XCTAssertEqual(editor.modelGuidanceDraft, "Other window")
        XCTAssertFalse(editor.modelGuidanceHasConflict)

        editor.modelGuidanceDraft = "Not for the workspace"
        editor.setInheritanceMode(.useWorkspaceOverrides, target: editor.editTarget)
        XCTAssertTrue(editor.modelGuidanceHasConflict, "Even identical text has a different write target")
        XCTAssertFalse(editor.restoreDefaultModelGuidance())
        XCTAssertFalse(editor.saveModelGuidanceDraft())
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: id)?.modelGuidance, "Other window")
        editor.reloadModelGuidanceDraft()
        store.setWorkspaceAgentModelsProfile(workspaceID: id, profile: .init(modelGuidance: "Newer local"))
        XCTAssertFalse(editor.restoreDefaultModelGuidance(), "A clean editor can also have a stale Restore action")
        XCTAssertEqual(editor.modelGuidanceDraft, "Newer local")
        XCTAssertEqual(store.globalAgentModelsProfile().modelGuidance, "Other window")
    }

    func testSetupDeferralOnlyBlocksSharedPickerUntilValidationCompletes() throws {
        let fixture = try makeFixture()
        let api = fixture.apiSettings
        defer { api.prepareForWindowClose() }
        api.isClaudeCodeConnected = true
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, settingsStore: fixture.store)
        let before = editor.editTarget
        let rows = AgentOnboardingGate.$testSetupPending.withValue({ true }) { editor.rolePickers }
        let shared = try XCTUnwrap(rows.first { $0.role == .explore })
        XCTAssertEqual(shared.title, "Finish Setup first")
        XCTAssertTrue(editor.roleModelMenuItems(for: shared, windowID: -1).isEmpty)
        XCTAssertEqual(rows.filter { $0.state == .ready }.map(\.role), [.pair, .engineer, .design])
        XCTAssertNil(api.contextBuilderProviderValidationTask)

        let checking = try AgentOnboardingGate.$testSetupPending.withValue({ false }) { try sharedRow(editor) }
        XCTAssertEqual(checking.state, .checking)
        XCTAssertEqual(checking.title, "Checking agents…")
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
        XCTAssertEqual(try sharedRow(editor).state, .ready)
        XCTAssertEqual(editor.editTarget, before)
    }

    func testSharedPickerChecksBothOperationsWithoutSavingRecommendationsOrFallbacks() throws {
        let fixture = try makeFixture()
        let api = fixture.apiSettings, store = fixture.store
        defer { api.prepareForWindowClose() }
        let initial = AgentModelsSettingsProfile(contextBuilderAgentRaw: "claudeCode", contextBuilderModelsByAgent: ["claudeCode": "sonnet"])
        store.setGlobalAgentModelsProfile(initial, contextBuilderWriteIntent: .preserveExistingOwnership)
        let before = store.globalDefaults.didUserSetDiscoverAgentDefaults
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, settingsStore: store)
        XCTAssertEqual(editor.rolePickers.map(\.role), [.pair, .engineer, .design, .explore])
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [])
        XCTAssertEqual(try sharedRow(editor).state, .unavailable)
        api.applyCLIAvailability(standalone: true, runtime: true, devin: false)
        XCTAssertEqual(try sharedRow(editor).state, .noCommonModel, "Standalone Antigravity can build context but cannot run Explorer")
        api.isCodexConnected = true
        api.isClaudeCodeConnected = true
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
        let row = try sharedRow(editor)
        XCTAssertEqual(row.state, .ready)
        XCTAssertNil(row.warning, "An automatic Explorer choice isn't a second saved preference")
        let menu = editor.roleModelMenuItems(for: row, windowID: -1)
        XCTAssertEqual(menu.filter { $0.submenuItems != nil }.map(\.title), [AgentProviderKind.claudeCode.displayName])
        api.isClaudeCodeConnected = false
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.codexExec])
        for _ in 0 ..< 3 {
            let fallback = try sharedRow(editor)
            XCTAssertNil(fallback.selection, "The temporary fallback isn't a shared saved choice")
            XCTAssertNil(fallback.effortProvider)
            XCTAssertNotNil(fallback.warning)
            _ = editor.roleModelMenuItems(for: fallback, windowID: -1)
        }
        XCTAssertEqual(store.globalAgentModelsProfile(), initial)
        XCTAssertEqual(store.globalDefaults.didUserSetDiscoverAgentDefaults, before)
    }

    func testSharedMenuReplacesDivergentSavedChoicesOnEveryPickAndReopensGlobalResults() async throws {
        let fixture = try makeFixture(features: [.contextBuilder: false])
        let api = fixture.apiSettings, store = fixture.store, id = UUID()
        defer { api.prepareForWindowClose() }
        api.isCodexConnected = true
        api.isClaudeCodeConnected = true
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.codexExec, .claudeCode])
        let initial = AgentModelsSettingsProfile(
            modelGuidance: "Keep this", contextBuilderAgentRaw: "claudeCode", contextBuilderModelsByAgent: ["claudeCode": "sonnet"],
            mcpAgentRoleOverrides: ["explore": "codexExec:\(AgentModel.gpt56SolLow.rawValue)", "pair": "claudeCode:sonnet"],
            restrictMCPAgentDiscoveryToRoleLabels: true
        )
        store.setGlobalAgentModelsProfile(initial, contextBuilderWriteIntent: .preserveExistingOwnership)
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, workspaceID: id, settingsStore: store)
        let conflict = try sharedRow(editor)
        XCTAssertNotNil(conflict.warning)
        XCTAssertTrue(try XCTUnwrap(conflict.detail).contains(AgentModel.gpt56SolLow.rawValue))
        XCTAssertTrue(try XCTUnwrap(conflict.detail).contains("sonnet"))
        XCTAssertNil(conflict.selection)
        XCTAssertEqual(store.globalAgentModelsProfile(), initial)
        var expected = initial
        for model in [AgentModel.gpt56SolHigh, .gpt56SolMedium] {
            let choose = try codexAction(model, in: editor)
            choose()
            expected.mcpAgentRoleOverrides?["explore"] = "codexExec:\(model.rawValue)"
            expected.contextBuilderAgentRaw = "codexExec"
            expected.contextBuilderModelsByAgent?["codexExec"] = model.rawValue
            XCTAssertEqual(store.globalAgentModelsProfile(), expected)
            XCTAssertNil(try sharedRow(editor).warning)
            XCTAssertEqual(try sharedRow(editor).selection?.modelRaw, model.rawValue)
            XCTAssertNil(store.workspaceAgentModelsProfile(for: id))
            XCTAssertEqual(store.globalDefaults.didUserSetDiscoverAgentDefaults, true)
        }
        await store.settleDeferredProfileSavesForTermination()
        let fresh = GlobalSettingsStore(defaults: fixture.defaults, fileStore: GlobalSettingsFileStore(fileURL: fixture.fileURL))
        XCTAssertEqual(fresh.globalAgentModelsProfile(), expected)
        XCTAssertFalse(fresh.optionalFeatures().isOn(.contextBuilder), "Changing defaults cannot turn on a feature")
        XCTAssertEqual(ContextBuilderExecutionService.discoverySelection(
            availability: api.contextBuilderRestorationAvailabilityContext, workspaceID: id, settingsManager: fresh
        )?.modelRaw, AgentModel.gpt56SolMedium.rawValue)
    }

    func testSharedMenuRejectsStaleScopeWindowProfileAndProvider() async throws {
        let fixture = try makeFixture()
        let api = fixture.apiSettings, store = fixture.store, id = UUID()
        defer { api.prepareForWindowClose() }
        api.isCodexConnected = true
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.codexExec])
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, workspaceID: id, settingsStore: store, notificationCenter: NotificationCenter())
        let global = store.globalAgentModelsProfile()
        let staleWindow = try codexAction(.gpt56SolHigh, in: editor)
        editor.updateWorkspaceContext(workspaceID: UUID(), workspaceName: "Other")
        staleWindow()
        XCTAssertEqual(store.globalAgentModelsProfile(), global, "Both workspaces inherit global settings")
        editor.updateWorkspaceContext(workspaceID: id, workspaceName: "Original")
        let staleScope = try codexAction(.gpt56SolHigh, in: editor)
        store.setWorkspaceAgentModelsInheritanceMode(workspaceID: id, mode: .useWorkspaceOverrides)
        staleScope()
        XCTAssertEqual(editor.editingScope, .workspace(id))
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: id), global)
        let staleProfile = try codexAction(.gpt56SolHigh, in: editor)
        let external = AgentModelsSettingsProfile(
            contextBuilderAgentRaw: "claudeCode", contextBuilderModelsByAgent: ["claudeCode": "sonnet"],
            mcpAgentRoleOverrides: ["explore": "codexExec:\(AgentModel.gpt56SolLow.rawValue)"]
        )
        store.setWorkspaceAgentModelsProfile(workspaceID: id, profile: external)
        editor.reloadModelGuidanceDraft() // The cache has caught up while the menu is still tracking.
        staleProfile()
        let unverified = try codexAction(.gpt56SolHigh, in: editor)
        api.setContextBuilderProviderVerified(.codexExec, verified: false)
        unverified()
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: id), external)
        XCTAssertEqual(store.globalAgentModelsProfile(), global)
        await store.settleDeferredProfileSavesForTermination()
    }

    func testPerRowResetKeepsTheSharedPairAndResetBothPreservesUnrelatedSettings() async throws {
        let fixture = try makeFixture()
        let api = fixture.apiSettings, store = fixture.store, id = UUID()
        defer { api.prepareForWindowClose() }
        api.isClaudeCodeConnected = true
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.claudeCode])
        let effort = ACPModelParameterSelection(providerID: .openCode, baseModelRaw: "fixture/a", kind: .thinking, configID: "level", valueRaw: "high")
        var expected = AgentModelsSettingsProfile(
            modelGuidance: "Local guidance", contextBuilderAgentRaw: "openCode",
            contextBuilderModelsByAgent: ["openCode": "fixture/a", "claudeCode": "sonnet"],
            mcpAgentRoleOverrides: ["pair": "claudeCode:sonnet", "engineer": "claudeCode:opus", "explore": "openCode:fixture/a"],
            restrictMCPAgentDiscoveryToRoleLabels: true, mcpAgentRoleModelParameters: ["explore": [effort]],
            contextBuilderModelParametersByAgent: ["openCode": [effort]]
        )
        store.setWorkspaceAgentModelsProfile(workspaceID: id, profile: expected)
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, workspaceID: id, settingsStore: store)
        let stale = try sharedRow(editor)
        try editor.clearRolePin(XCTUnwrap(editor.rolePickers.first { $0.role == .engineer }))
        expected.mcpAgentRoleOverrides?["engineer"] = nil
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: id), expected)
        editor.clearRolePin(stale)
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: id), expected, "A stale reset cannot clear either default")

        try editor.clearRolePin(sharedRow(editor))
        expected.mcpAgentRoleOverrides?["explore"] = nil
        expected.contextBuilderAgentRaw = nil
        expected.contextBuilderModelsByAgent?["openCode"] = nil
        expected.mcpAgentRoleModelParameters = nil
        expected.contextBuilderModelParametersByAgent = nil
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: id), expected)
        await store.settleDeferredProfileSavesForTermination()
        let reopened = GlobalSettingsStore(defaults: fixture.defaults, fileStore: GlobalSettingsFileStore(fileURL: fixture.fileURL))
        XCTAssertEqual(reopened.workspaceAgentModelsProfile(for: id), expected)
    }

    func testCursorMenuPairsExactEffortAndClearWithoutErasingOtherModelMemory() async throws {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .cursor)
        defer { registry.test_reset(providerID: .cursor) }
        let model = AgentModel.cursorComposer2.rawValue
        let definition = ACPModelParameterDefinition(
            kind: .thinking, configID: "vendor-selector", displayName: "Effort",
            choices: [.init(rawValue: "deep", displayName: "Think deeply")], currentValueRaw: "deep"
        )
        let options = [model, "other-model"].map { AgentModelOption(rawValue: $0, displayName: $0, description: nil, isDefault: false) }
        _ = registry.updateDiscoveredModels(.init(
            options: options, currentModelRaw: model, modelParameterSets: [.init(baseModelRaw: model, parameters: [definition])]
        ), for: .cursor)
        let fixture = try makeFixture(features: [.cursor: true])
        let api = fixture.apiSettings, store = fixture.store
        defer { api.prepareForWindowClose() }
        api.isCursorConnected = true
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.cursor])
        let memory = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: "other-model", kind: .thinking, configID: "other", valueRaw: "low")
        let speed = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: model, kind: .speed, configID: "fast", valueRaw: "true")
        let pin = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: model, kind: .thinking, configID: "vendor-selector", valueRaw: "deep")
        let initial = AgentModelsSettingsProfile(
            contextBuilderAgentRaw: "cursor", contextBuilderModelsByAgent: ["cursor": model],
            mcpAgentRoleOverrides: ["explore": "cursor:\(model)"], mcpAgentRoleModelParameters: ["explore": [memory]],
            contextBuilderModelParametersByAgent: ["cursor": [speed]]
        )
        store.setGlobalAgentModelsProfile(initial, contextBuilderWriteIntent: .userInitiated)
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, settingsStore: store)
        XCTAssertNil(try sharedRow(editor).warning, "Neither a different model's effort nor speed is a conflict")
        let choose = try menuAction(in: editor, agent: .cursor, title: "Think deeply")
        choose()
        var expected = initial
        expected.mcpAgentRoleModelParameters?["explore"] = [memory, pin]
        expected.contextBuilderModelParametersByAgent?["cursor"] = [speed, pin]
        XCTAssertEqual(store.globalAgentModelsProfile(), expected)
        let clear = try menuAction(in: editor, agent: .cursor, title: "Use Runtime Default")
        clear()
        XCTAssertEqual(store.globalAgentModelsProfile(), initial)

        let automatic = try XCTUnwrap(editor.rolePickers.first { $0.role == .engineer })
        XCTAssertFalse(automatic.hasPin)
        editor.setRoleEffort(for: automatic, configID: definition.configID, value: "deep", workspacePath: nil, observation: nil)
        XCTAssertEqual(store.globalAgentModelsProfile().mcpAgentRoleOverrides?["engineer"], "cursor:\(model)")
        XCTAssertEqual(store.globalAgentModelsProfile().mcpAgentRoleModelParameters?["engineer"], [pin])
        XCTAssertEqual(store.globalAgentModelsProfile().contextBuilderModelParametersByAgent, initial.contextBuilderModelParametersByAgent)

        let stale = try menuAction(in: editor, agent: .cursor, title: "Think deeply")
        let before = store.globalAgentModelsProfile()
        _ = registry.updateDiscoveredModels(.init(options: options, currentModelRaw: model, modelParameterSets: [], hasModelParameterMetadata: true), for: .cursor)
        stale()
        XCTAssertEqual(store.globalAgentModelsProfile(), before, "An effort no longer advertised must not be written")
        await store.settleDeferredProfileSavesForTermination()
    }

    func testOpenCodeEffortRequiresCurrentWorkspaceModelAndExactAdvertisedValue() async throws {
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .openCode)
        defer { registry.test_reset(providerID: .openCode) }
        let raw = "fixture/explicit"
        _ = registry.updateDiscoveredModels(.init(
            options: [.init(rawValue: raw, displayName: raw, description: nil, isDefault: true)], currentModelRaw: raw
        ), for: .openCode)
        let fixture = try makeFixture(features: [.openCode: true])
        let api = fixture.apiSettings, store = fixture.store, id = UUID()
        defer { api.prepareForWindowClose() }
        api.isOpenCodeConnected = true
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.openCode])
        let initial = AgentModelsSettingsProfile(
            contextBuilderAgentRaw: "openCode", contextBuilderModelsByAgent: ["openCode": raw],
            mcpAgentRoleOverrides: ["explore": "openCode:\(raw)"]
        )
        store.setWorkspaceAgentModelsProfile(workspaceID: id, profile: initial)
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, workspaceID: id, settingsStore: store, notificationCenter: NotificationCenter())
        let row = try sharedRow(editor)
        let path = "/fixture/workspace"
        let definition = ACPModelParameterDefinition(
            kind: .thinking, configID: "reasoning", displayName: "Thinking",
            choices: [.init(rawValue: "high", displayName: "High")], currentValueRaw: "high"
        )
        let observation = OpenCodeACPModelParameterSnapshot(
            key: .init(workspacePath: path, modelRaw: raw),
            state: .available(.init(baseModelRaw: raw, parameters: [definition])), updatedAt: Date()
        )
        for (root, key, value) in [("/other", "reasoning", "high"), (path, "wrong", "high"), (path, "reasoning", "max")] {
            editor.setRoleEffort(for: row, configID: key, value: value, workspacePath: root, observation: observation)
            XCTAssertEqual(store.workspaceAgentModelsProfile(for: id), initial)
        }
        editor.setRoleEffort(for: row, configID: "reasoning", value: "high", workspacePath: path, observation: observation)
        let pin = ACPModelParameterSelection(providerID: .openCode, baseModelRaw: raw, kind: .thinking, configID: "reasoning", valueRaw: "high")
        var expected = initial
        expected.mcpAgentRoleModelParameters = ["explore": [pin]]
        expected.contextBuilderModelParametersByAgent = ["openCode": [pin]]
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: id), expected)
        let stale = try sharedRow(editor)
        store.setWorkspaceAgentModelsInheritanceMode(workspaceID: id, mode: .useGlobalSettings)
        editor.setRoleEffort(for: stale, configID: "reasoning", value: nil, workspacePath: path, observation: observation)
        XCTAssertEqual(store.workspaceAgentModelsSettings(for: id).inheritanceMode, .useGlobalSettings)
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: id), expected)
        XCTAssertNil(store.globalAgentModelsProfile().mcpAgentRoleOverrides)
        await store.settleDeferredProfileSavesForTermination()
    }

    private func sharedRow(_ editor: AgentModelsSettingsViewModel) throws -> AgentModelsSettingsViewModel.RolePicker {
        try XCTUnwrap(editor.rolePickers.first { $0.role == .explore })
    }

    private func codexAction(_ model: AgentModel, in editor: AgentModelsSettingsViewModel) throws -> () -> Void {
        let option = try XCTUnwrap(
            AgentModelCatalog.options(for: .codexExec, availability: editor.availability, surface: .headless)
                .first { $0.rawValue == model.rawValue }
        )
        return try menuAction(in: editor, agent: .codexExec, title: option.displayName)
    }

    private func menuAction(in editor: AgentModelsSettingsViewModel, agent: AgentProviderKind, title: String) throws -> () -> Void {
        func find(in menu: NSMenu) -> NSMenuItem? {
            for item in menu.items {
                if item.title == title, item.action != nil { return item }
                if let submenu = item.submenu, let result = find(in: submenu) { return result }
            }
            return nil
        }
        let menu = try NSMenu.stableMenu(from: editor.roleModelMenuItems(for: sharedRow(editor), windowID: -1))
        let provider = try XCTUnwrap(menu.items.first { $0.title == agent.displayName }?.submenu)
        let item = try XCTUnwrap(find(in: provider), title)
        let target = try XCTUnwrap(item.target as? NSObject)
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(item.isEnabled)
        return { _ = target.perform(action, with: item) }
    }

    private func makeFixture(globalDefaults: GlobalDefaults? = nil, features: [OptionalFeature: Bool] = [:]) throws -> (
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
        if !features.isEmpty { store.setFeatures(features) }
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false }, antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }, featureSettings: store
        )
        apiSettings.isClaudeCodeConnected = false
        apiSettings.isCodexConnected = false
        apiSettings.isCursorConnected = false
        apiSettings.isOpenCodeConnected = false
        apiSettings.isGrokBuildConnected = false
        return (store, apiSettings, defaults, fileURL)
    }
}
