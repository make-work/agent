import Combine
import Foundation
import MCP
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptFoundation
import RepoPromptHTTPProviders
@testable import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

/// Every "nothing starts while off" check is paired with "exactly one start while on".
@MainActor
final class ProviderFeatureSwitchTests: XCTestCase {
    /// Counts calls from any thread.
    private final class Counter: Sendable {
        private let count = OSAllocatedUnfairLock(initialState: 0)

        var value: Int {
            count.withLock { $0 }
        }

        func add() {
            count.withLock { $0 += 1 }
        }
    }

    override func tearDown() async throws {
        GlobalSettingsStore.shared.setFeatures(everyProvider(true))
        try await super.tearDown()
    }

    /// Switches a provider for code that reads the shared store, which is isolated in a test process.
    private func turn(_ feature: OptionalFeature, on: Bool) {
        GlobalSettingsStore.shared.setFeatures([feature: on])
        XCTAssertEqual(GlobalSettingsStore.sharedOptionalFeatures().isOn(feature), on)
    }

    private func assertDisabled(
        _ expected: OptionalFeature,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("\(expected) must refuse to start", file: file, line: line)
        } catch let AIProviderError.providerDisabled(detail) {
            XCTAssertTrue(detail.hasPrefix("\(expected.name) is turned off."), detail, file: file, line: line)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    // MARK: - Launching

    func testOneShotProvidersReadTheirKeyOnlyWhileOn() async throws {
        let cases: [(model: AIModel, account: SecureStorageAccount)] = [
            (.openrouterGpt5, .openRouterAPI),
            (.ollama, .ollamaURL),
            (.deepseekChat, .deepSeekAPI)
        ]
        for (model, account) in cases {
            let feature = try XCTUnwrap(model.providerType.optionalFeature)
            let storage = TestSecureStorageBackend(values: [account: "http://localhost:11434"])
            let pool = DisposableProviderPool(keyManager: KeyManager(secureService: SecureKeysService(secureStorage: storage)))

            turn(feature, on: false)
            await assertDisabled(feature) { _ = try await pool.createProvider(for: model) }
            XCTAssertEqual(storage.calls.count, 0, "\(feature)")

            turn(feature, on: true)
            _ = try await pool.createProvider(for: model)
            XCTAssertEqual(storage.calls.map(\.account), [account], "\(feature)")
        }
    }

    func testCustomEndpointThatIsOffNeverFallsThroughToAnotherProvider() async {
        turn(.customEndpoint, on: false)
        await assertDisabled(.customEndpoint) {
            _ = try await AIProviderFactory.createProvider(for: .customProvider, key: "key")
        }
    }

    func testGrokBuildReadsItsKeyOnlyWhileOn() async throws {
        let reads = Counter()
        let readKey: ACPAgentProviderFactory.GrokAPIKeyProvider = {
            reads.add()
            return nil
        }
        turn(.grokBuild, on: false)
        await assertDisabled(.grokBuild) {
            _ = try await ACPAgentProviderFactory.makeProvider(for: .grokBuild, modelString: nil, grokAPIKeyProvider: readKey)
        }
        XCTAssertEqual(reads.value, 0)

        turn(.grokBuild, on: true)
        let provider = try await ACPAgentProviderFactory.makeProvider(for: .grokBuild, modelString: nil, grokAPIKeyProvider: readKey)
        XCTAssertNotNil(provider)
        XCTAssertEqual(reads.value, 1)
    }

    func testACPAgentsLaunchOnlyWhileOn() async throws {
        for agent in [AgentProviderKind.openCode, .cursor, .devin] {
            let feature = try XCTUnwrap(agent.optionalFeature)
            turn(feature, on: false)
            await assertDisabled(feature) {
                _ = try await ACPAgentProviderFactory.makeProvider(for: agent, modelString: nil)
            }
            let refused = AgentRuntimeProviderService.shared.makeProvider(for: agent)
            XCTAssertTrue(refused is UnsupportedHeadlessAgentProvider, agent.rawValue)

            turn(feature, on: true)
            let provider = try await ACPAgentProviderFactory.makeProvider(for: agent, modelString: nil)
            XCTAssertNotNil(provider, agent.rawValue)
            if AgentOperationEligibility.AgentOperation.contextBuilder.supports(agent) {
                let headless = AgentRuntimeProviderService.shared.makeProvider(for: agent)
                XCTAssertFalse(headless is UnsupportedHeadlessAgentProvider, agent.rawValue)
            }
        }
    }

    func testCompatibleBackendReadsItsSecretOnlyWhileOn() async throws {
        let reads = Counter()
        let resolver = ClaudeCodeLaunchEnvironmentResolver(zaiKeyProvider: {
            reads.add()
            return "zai-key"
        })
        turn(.compatibleBackends, on: false)
        await assertDisabled(.compatibleBackends) {
            _ = try await resolver.resolve(variant: .glm, requestedModel: nil)
        }
        XCTAssertEqual(reads.value, 0)

        // Claude Code itself is not optional.
        _ = try await resolver.resolve(variant: .standard, requestedModel: nil)
        XCTAssertEqual(reads.value, 0)

        turn(.compatibleBackends, on: true)
        _ = try await resolver.resolve(variant: .glm, requestedModel: nil)
        XCTAssertEqual(reads.value, 1)
    }

    // MARK: - Discovery

    func testGrokBuildDiscoveryStartsOnlyWhileOn() async throws {
        let starts = Counter()
        let client = GrokBuildACPControllerModelDiscoveryClient(providerFactory: { _ in
            starts.add()
            return nil
        })
        turn(.grokBuild, on: false)
        await assertDisabled(.grokBuild) { _ = try await client.discoverModels(workspacePath: nil) }
        XCTAssertEqual(starts.value, 0)

        turn(.grokBuild, on: true)
        _ = try await client.discoverModels(workspacePath: nil)
        XCTAssertEqual(starts.value, 1)
    }

    func testDevinChecksTheDiskAndStartsOnlyWhileOn() async {
        let diskChecks = Counter()
        let sessions = Counter()
        let service = DevinModelDiscoveryService(
            isInstalled: {
                diskChecks.add()
                return true
            },
            runSession: { _ in
                sessions.add()
                return 1
            }
        )
        turn(.devin, on: false)
        let refused = await service.discoverIfNeeded()
        XCTAssertEqual(refused, .cancelled)
        XCTAssertEqual(diskChecks.value, 0)
        XCTAssertEqual(sessions.value, 0)

        turn(.devin, on: true)
        let discovered = await service.discoverIfNeeded()
        XCTAssertEqual(discovered, .discovered(modelCount: 1))
        XCTAssertEqual(diskChecks.value, 1)
        XCTAssertEqual(sessions.value, 1)
    }

    func testPollerFollowsTheSwitchWithoutARestart() async throws {
        let (store, cleanup) = try makeStore()
        defer { cleanup() }
        let (events, continuation) = AsyncStream<String>.makeStream()
        let follower = Task {
            await followProviderSwitch(
                .cursor,
                in: store,
                suspend: { continuation.yield("suspend") },
                resume: { continuation.yield("resume") }
            )
        }
        defer { follower.cancel() }
        var iterator = events.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(initial, "suspend")
        store.setFeatures([.cursor: true])
        let afterOn = await iterator.next()
        XCTAssertEqual(afterOn, "resume")
        store.setFeatures([.cursor: false])
        let afterOff = await iterator.next()
        XCTAssertEqual(afterOff, "suspend")
    }

    // MARK: - Availability and saved choices

    func testAvailabilityChecksOnlyProvidersThatAreOn() {
        let devinChecks = Counter()
        let backendChecks = Counter()
        func detect(_ on: Set<OptionalFeature>) -> AgentModelCatalog.AvailabilityContext {
            .detect(
                features: OptionalFeatureSnapshot(stored: everyProvider(false).merging(on.map { ($0, true) }) { $1 }),
                isDevinInstalled: {
                    devinChecks.add()
                    return true
                },
                isBackendAvailable: { _ in
                    backendChecks.add()
                    return true
                }
            )
        }
        let off = detect([])
        XCTAssertFalse(off.openCodeAvailable || off.devinAvailable || off.zaiConfigured || off.kimiConfigured)
        XCTAssertFalse(off.customClaudeCompatibleConfigured)
        XCTAssertTrue(off.claudeCodeAvailable && off.codexAvailable)
        XCTAssertEqual(devinChecks.value, 0)
        XCTAssertEqual(backendChecks.value, 0)

        let on = detect([.openCode, .devin, .compatibleBackends])
        XCTAssertTrue(on.openCodeAvailable && on.devinAvailable && on.zaiConfigured && on.kimiConfigured)
        XCTAssertTrue(on.customClaudeCompatibleConfigured)
        XCTAssertEqual(devinChecks.value, 1)
        XCTAssertEqual(backendChecks.value, 3)
    }

    func testMaskHidesOnlyProvidersThatAreOff() {
        let everything = AgentProviderKind.allCases.reduce(AgentModelCatalog.AvailabilityContext.none) {
            $0.assumingAvailable($1)
        }
        XCTAssertEqual(everything.masked(by: OptionalFeatureSnapshot(stored: everyProvider(true))), everything)

        let masked = everything.masked(by: OptionalFeatureSnapshot(stored: everyProvider(false)))
        for agent in AgentProviderKind.allCases {
            XCTAssertEqual(
                AgentModelCatalog.isAgentAvailable(agent, availability: masked),
                agent.optionalFeature == nil,
                agent.rawValue
            )
        }
    }

    func testSavedChoiceOfAnOffProviderIsKeptUnchanged() {
        turn(.cursor, on: false)
        let kept = AgentModelCatalog.normalizeSelection(
            agentRaw: AgentProviderKind.cursor.rawValue,
            modelRaw: "retired-model",
            availability: .none.assumingAvailable(.claudeCode)
        )
        XCTAssertEqual(kept.agent, .cursor)
        XCTAssertEqual(kept.modelRaw, "retired-model")

        // With the switch on, an unavailable provider still falls back as it did before.
        turn(.cursor, on: true)
        let replaced = AgentModelCatalog.normalizeSelection(
            agentRaw: AgentProviderKind.cursor.rawValue,
            modelRaw: "retired-model",
            availability: .none.assumingAvailable(.claudeCode)
        )
        XCTAssertEqual(replaced.agent, .claudeCode)
    }

    func testRolePinnedToAnOffProviderIsRefusedByName() throws {
        let store = GlobalSettingsStore.shared
        let role = AgentModelCatalog.TaskLabelKind.explore
        let savedPins = store.mcpAgentRoleOverrides(scope: .global)
        defer { store.updateMCPAgentRoleOverrides(savedPins, scope: .global, commit: true) }
        MCPAgentRoleDefaultsService.setSelection(.init(agent: .cursor, modelRaw: "pinned-model"), for: role, scope: .global)
        let pins = store.mcpAgentRoleOverrides(scope: .global)
        turn(.cursor, on: false)
        let message = try XCTUnwrap(AgentProviderKind.cursor.switchedOffMessage)

        // With and without another agent that could serve as the recommended default.
        for availability in [AgentModelCatalog.AvailabilityContext.none, .none.assumingAvailable(.claudeCode)] {
            for modelID in [role.rawValue, "cursor:pinned-model"] {
                XCTAssertThrowsError(try AgentMCPSelectionResolver.resolve(modelID: modelID, availability: availability)) { error in
                    guard case let MCPError.invalidParams(detail) = error else { return XCTFail("\(error)") }
                    XCTAssertEqual(detail, message)
                }
            }
        }
        let resolution = try XCTUnwrap(MCPAgentRoleDefaultsService.effectiveSelection(
            for: role, availability: .none.assumingAvailable(.claudeCode)
        ))
        XCTAssertEqual(resolution.pinState.message, message, "Settings must not promise another provider")
        XCTAssertEqual(store.mcpAgentRoleOverrides(scope: .global), pins)
    }

    // MARK: - Settings tool

    func testSettingsToolListsModelsOnlyFromProvidersThatAreOn() async throws {
        let (store, cleanup) = try makeStore()
        defer { cleanup() }
        let service = AppSettingsMCPService(store: store)
        func cursorModelCount(key: String) async throws -> Int {
            let reply = try await service.handleForTesting([
                "op": .string("options"),
                "key": .string(key),
                "agent": .string(AgentProviderKind.cursor.rawValue)
            ])
            return try XCTUnwrap(reply.objectValue?["options"]?.arrayValue).count
        }

        // The two settings are served by different catalogs.
        for key in ["context_builder.model", "models.planning_model"] {
            turn(.cursor, on: false)
            let whileOff = try await cursorModelCount(key: key)
            XCTAssertEqual(whileOff, 0, key)

            turn(.cursor, on: true)
            let whileOn = try await cursorModelCount(key: key)
            XCTAssertGreaterThan(whileOn, 0, key)
        }
    }

    // MARK: - Stored keys

    func testStoredKeysAreReadOnlyForProvidersThatAreOn() async throws {
        let alwaysOn: [SecureStorageAccount] = [.anthropicAPI, .openAIAPI, .geminiAPI]
        let off = try makeSettings()
        await off.model.loadAllKeys()
        XCTAssertEqual(off.reads(), alwaysOn)

        let cases: [(feature: OptionalFeature, accounts: [SecureStorageAccount])] = [
            (.openRouter, [.openRouterAPI]),
            (.azure, [.azureAPI]),
            (.customEndpoint, [.customProviderAPI]),
            (.otherHTTP, Self.otherHTTPAccounts)
        ]
        for (feature, accounts) in cases {
            let on = try makeSettings(on: [feature])
            await on.model.loadAllKeys()
            let reads = on.reads().filter { !alwaysOn.contains($0) }
            XCTAssertEqual(reads.count, accounts.count, "\(feature)")
            XCTAssertEqual(Set(reads), Set(accounts), "\(feature)")
        }
    }

    func testGLMKeepsWorkingWhileOtherHTTPIsOff() async throws {
        let settings = try makeSettings(on: [.compatibleBackends], values: [.zAIAPI: "zai-key"])
        ClaudeCodeGLMIntegration.setConfigured(false)
        await settings.model.loadAllKeys()
        XCTAssertEqual(settings.reads().filter(Self.otherHTTPAccounts.contains), [.zAIAPI])
        XCTAssertTrue(ClaudeCodeGLMIntegration.isConfigured())
        XCTAssertEqual(settings.model.zaiApiKey, "")
        XCTAssertFalse(settings.model.isZaiKeyValid)

        // Neither a key nobody may read nor one that cannot be read means "not configured".
        let bothOff = try makeSettings(values: [.zAIAPI: "zai-key"])
        await bothOff.model.loadAllKeys()
        XCTAssertFalse(bothOff.reads().contains(.zAIAPI))
        XCTAssertTrue(ClaudeCodeGLMIntegration.isConfigured())

        let unreadable = try makeSettings(on: [.compatibleBackends])
        unreadable.storage.getErrors[.zAIAPI] = .interactionNotAllowed
        await unreadable.model.loadAllKeys()
        XCTAssertTrue(ClaudeCodeGLMIntegration.isConfigured())
    }

    // MARK: - Switching while the app runs

    func testSwitchingOffAndOnKeepsTheKeyAndTheSavedModel() async throws {
        let settings = try makeSettings(on: [.otherHTTP], values: [.ollamaURL: "http://ollama.test"])
        let savedModel = GlobalSettingsStore.shared.preferredComposeModelRaw()
        defer { GlobalSettingsStore.shared.setPreferredComposeModelRaw(savedModel) }
        GlobalSettingsStore.shared.setPreferredComposeModelRaw(AIModel.deepseekChat.rawValue)
        await settings.model.loadAllKeys()
        XCTAssertEqual(settings.model.ollamaURL, "http://ollama.test")

        await expect(settings.model.$isOllamaURLValid, toBecome: false) {
            settings.store.setFeatures([.otherHTTP: false])
        }
        XCTAssertNotEqual(settings.model.ollamaURL, "http://ollama.test")
        XCTAssertEqual(settings.storage.value(for: .ollamaURL), "http://ollama.test")
        XCTAssertTrue(settings.storage.calls.allSatisfy { $0.operation == .get })
        XCTAssertEqual(GlobalSettingsStore.shared.preferredComposeModelRaw(), AIModel.deepseekChat.rawValue)

        await expect(settings.model.$isOllamaURLValid, toBecome: true) {
            settings.store.setFeatures([.otherHTTP: true])
        }
        XCTAssertEqual(settings.model.ollamaURL, "http://ollama.test")
    }

    func testSwitchingAzureOffDropsARunningDeploymentLookup() async throws {
        let configuration = try AzureOpenAIConfiguration(
            baseURL: XCTUnwrap(URL(string: "https://azure.test")), apiKey: "key", apiVersion: "2025-04-01-preview"
        )
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(configuration), encoding: .utf8))
        let settings = try makeSettings(on: [.azure], values: [.azureAPI: json])
        await settings.model.loadAllKeys()
        XCTAssertTrue(settings.model.isAzureKeyValid)
        let client = HeldAzureClient()
        let lookup = Task { await settings.model.updateAzureModels(httpClient: client) }
        settings.model.azureModelsTask = lookup
        await fulfillment(of: [client.started], timeout: 5)

        settings.store.setFeatures([.azure: false])
        settings.model.applyProviderSwitches()
        XCTAssertTrue(lookup.isCancelled)
        client.answer.finish()
        await lookup.value
        XCTAssertEqual(settings.model.availableAzureModels, AzureOpenAIProvider.defaultModelDescriptors)
    }

    func testSwitchingOffKeepsConnectedFlags() throws {
        let flags = ["OpenCodeCLIConnected", "CursorCLIConnected", "GrokBuildCLIConnected"]
        preserveDefaults(flags)
        for flag in flags {
            UserDefaults.standard.set(true, forKey: flag)
        }
        // Stored keys are never loaded here, so no subscription starts while the providers are on.
        let settings = try makeSettings(on: [.openCode, .cursor, .grokBuild])
        let whileOn = settings.model.agentModeAvailabilityContext
        XCTAssertTrue(whileOn.openCodeAvailable && whileOn.cursorAvailable && whileOn.grokBuildAvailable)

        settings.store.setFeatures([.openCode: false, .cursor: false, .grokBuild: false])
        settings.model.applyProviderSwitches()
        let whileOff = settings.model.agentModeAvailabilityContext
        XCTAssertFalse(whileOff.openCodeAvailable || whileOff.cursorAvailable || whileOff.grokBuildAvailable)
        XCTAssertTrue(settings.model.directConnectedCLIProviders.isDisjoint(with: [.openCode, .cursor, .grokBuild]))
        XCTAssertTrue(settings.model.isOpenCodeConnected && settings.model.isCursorConnected && settings.model.isGrokBuildConnected)
        for flag in flags {
            XCTAssertTrue(UserDefaults.standard.bool(forKey: flag), flag)
        }
    }

    func testSavingAKeyTurnsItsProviderOnAndKeepsWhatWasTyped() async throws {
        // The Z.AI key is loaded last, so the whole load has finished once it is published.
        let settings = try makeSettings(values: [.zAIAPI: "zai-key"])
        settings.model.groqApiKey = "typed"
        await expect(settings.model.$isZaiKeyValid, toBecome: true) {
            settings.model.turnOn(.otherHTTP, connecting: .groq)
        }
        XCTAssertEqual(settings.store.storedFeatureChoice(.otherHTTP), true)
        XCTAssertEqual(settings.model.groqApiKey, "typed")
        XCTAssertFalse(settings.reads().contains(.groqAPI))
    }

    func testTurningOnACompatibleBackendTurnsItsProviderOn() throws {
        preserveDefaults([ClaudeCodeCompatibleBackendStore.configsDefaultsKey])
        let settings = try makeSettings()
        var backend = ClaudeCodeCompatibleBackendID.custom.defaultPreset
        backend.isEnabled = false
        settings.model.saveCompatibleBackendConfig(backend)
        XCTAssertEqual(settings.store.storedFeatureChoice(.compatibleBackends), false)

        backend.isEnabled = true
        settings.model.saveCompatibleBackendConfig(backend)
        XCTAssertEqual(settings.store.storedFeatureChoice(.compatibleBackends), true)

        // Later edits must not undo a switch the user turned off in the list.
        settings.store.setFeatures([.compatibleBackends: false])
        backend.displayName = "Renamed"
        settings.model.saveCompatibleBackendConfig(backend)
        XCTAssertEqual(settings.store.storedFeatureChoice(.compatibleBackends), false)
    }

    func testSetupOffersOnlyInstalledProviders() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, permissions) in [("cursor-agent", 0o755), ("devin", 0o755), ("grok", 0o644)] {
            let file = directory.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
        }
        XCTAssertEqual(
            AgentOnboardingWizardViewModel.installedProviders(environment: ["PATH": directory.path], additionalPaths: []),
            [.cursor, .devin]
        )
    }

    func testDevinIsLookedForOnlyWhileOn() throws {
        let diskChecks = Counter()
        let installed: @MainActor () -> Bool = {
            diskChecks.add()
            return true
        }
        _ = try makeSettings(devinInstalled: installed)
        XCTAssertEqual(diskChecks.value, 0)
        _ = try makeSettings(on: [.devin], devinInstalled: installed)
        XCTAssertEqual(diskChecks.value, 1)
    }

    func testEnablingACompatibleBackendTurnsTheFamilyOn() throws {
        let configKey = ClaudeCodeCompatibleBackendStore.configsDefaultsKey
        preserveDefaults([configKey])
        UserDefaults.standard.removeObject(forKey: configKey)
        let settings = try makeSettings()
        var config = settings.model.compatibleBackendConfig(for: .custom)
        XCTAssertFalse(config.isEnabled)

        config.displayName = "Mine"
        settings.model.saveCompatibleBackendConfig(config)
        XCTAssertFalse(settings.store.optionalFeatures().isOn(.compatibleBackends), "Editing is not enabling")

        config.isEnabled = true
        settings.model.saveCompatibleBackendConfig(config)
        XCTAssertTrue(settings.store.optionalFeatures().isOn(.compatibleBackends))
    }

    // MARK: - Fixtures

    /// Answers with one deployment, even when the lookup was cancelled meanwhile.
    private final class HeldAzureClient: RepoPromptFoundation.HTTPClient, @unchecked Sendable {
        let started = XCTestExpectation(description: "lookup starts")
        let answer: AsyncStream<Void>.Continuation
        private let answered: AsyncStream<Void>

        init() {
            (answered, answer) = AsyncStream<Void>.makeStream()
        }

        func data(for request: URLRequest) async throws -> RepoPromptFoundation.HTTPResponse {
            started.fulfill()
            for await _ in answered {}
            let url = try XCTUnwrap(request.url)
            let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return RepoPromptFoundation.HTTPResponse(data: Data(#"{"data":[{"id":"late","model":"gpt-4o","status":"succeeded"}]}"#.utf8), http: http)
        }

        func bytes(for _: URLRequest) async throws -> (bytes: URLSession.AsyncBytes, http: HTTPURLResponse) {
            throw CancellationError()
        }
    }

    private static let otherHTTPAccounts: [SecureStorageAccount] = [
        .ollamaURL, .deepSeekAPI, .fireworksAPI, .grokAPI, .groqAPI, .zAIAPI
    ]

    private struct Settings {
        let model: APISettingsViewModel
        let store: GlobalSettingsStore
        let storage: TestSecureStorageBackend

        func reads() -> [SecureStorageAccount] {
            storage.calls.filter { $0.operation == .get }.map(\.account)
        }
    }

    func testRefusedKeychainWriteLeavesCustomEndpointAndKeyUnchanged() async throws {
        let settings = try makeSettings(on: [.customEndpoint], values: [.customProviderAPI: "old-key"])
        let keys = settings.model.keyManager
        let old = try CustomProviderConfiguration(url: "https://old.example", defaultModel: "test", headers: [:], name: "Custom")
        let new = try CustomProviderConfiguration(url: "https://new.example", defaultModel: "test", headers: [:], name: "Custom")
        try CustomProviderConfiguration.save(old)
        settings.storage.saveErrors[.customProviderAPI] = .invalidOwnerEdit
        settings.storage.deleteErrors[.customProviderAPI] = .invalidOwnerEdit

        let changes: [(name: String, run: () async throws -> Void)] = [
            ("save", { try await CustomProviderConfiguration.save(new, apiKey: "new-key", keyManager: keys) }),
            ("clear key", { try await CustomProviderConfiguration.save(new, apiKey: "", keyManager: keys) }),
            ("delete provider", { try await settings.model.deleteCustomProvider() })
        ]
        for change in changes {
            do {
                try await change.run()
                XCTFail("\(change.name) must report the refused write")
            } catch {
                XCTAssertEqual(error as? KeychainService.KeychainError, .invalidOwnerEdit, change.name)
            }
            let key = try await keys.getAPIKey(for: .customProvider)
            XCTAssertEqual(key, "old-key", change.name)
            XCTAssertEqual(try CustomProviderConfiguration.load().url, old.url, change.name)
        }

        settings.storage.saveErrors = [:]
        try await CustomProviderConfiguration.save(new, apiKey: "new-key", keyManager: keys)
        let key = try await keys.getAPIKey(for: .customProvider)
        XCTAssertEqual(key, "new-key")
        XCTAssertEqual(try CustomProviderConfiguration.load().url, new.url)
    }

    // MARK: - Changed keys

    func testDeletedKeyIsNotUsedForTheNextRequest() async throws {
        preserveDefaults(Self.openAIAddressKeys)
        Self.openAIAddressKeys.forEach(UserDefaults.standard.removeObject)
        let settings = try makeSettings(values: [.openAIAPI: "fixture-value"])
        let pool = DisposableProviderPool(keyManager: settings.model.keyManager)

        let before = try await pool.createProvider(for: .gpt6Luna)
        XCTAssertEqual(key(of: before), "fixture-value")

        try await settings.model.keyManager.deleteAPIKey(for: .openAI)
        let after = try await pool.createProvider(for: .gpt6Luna)
        XCTAssertEqual(key(of: after), "")
    }

    func testChangedKeyReachesTheOtherWindows() async throws {
        let saving = try makeSettings(on: [.openRouter])
        let keys = saving.model.keyManager
        let other = try makeSettings(on: [.openRouter], keyManager: keys)

        await expect(other.model.$openRouterApiKey, toBecome: "fixture-value") {
            Task { try await keys.saveAPIKey("fixture-value", for: .openRouter) }
        }
        XCTAssertTrue(other.model.isOpenRouterKeyValid)
        await expect(other.model.$openRouterApiKey, toBecome: "") {
            Task { try await saving.model.deleteKey(for: .openRouter) }
        }
        XCTAssertFalse(other.model.isOpenRouterKeyValid)
    }

    func testOpenAIKeyAndAddressAreSavedOnlyTogether() async throws {
        preserveDefaults(Self.openAIAddressKeys)
        Self.openAIAddressKeys.forEach(UserDefaults.standard.removeObject)
        let settings = try makeSettings(values: [.openAIAPI: "old-value"])
        let keys = settings.model.keyManager
        func assertSaved(key: String, address: String?, _ message: String, line: UInt = #line) async throws {
            let savedKey = try await keys.getAPIKey(for: .openAI)
            XCTAssertEqual(savedKey, key, message, line: line)
            XCTAssertEqual(AIProviderFactory.storedAddress(for: .openAI), address, message, line: line)
        }

        settings.model.openAIBaseURL = "https://other.example"
        do {
            _ = try await settings.model.validateAndSaveOpenAIBaseURL()
            XCTFail("A saved key must not go to an address it was not tested with")
        } catch let AIProviderError.invalidConfiguration(detail) {
            XCTAssertFalse(detail.contains("old-value"))
        }
        try await assertSaved(key: "old-value", address: nil, "no key typed")

        // The Keychain and the preferences can't be written together, so what an interruption between
        // them would leave behind must not pair a key with an address it was not saved for.
        var addressDuringWrite: String?
        settings.storage.beforeSave = { addressDuringWrite = AIProviderFactory.storedAddress(for: .openAI) }
        func save(_ key: String) async throws {
            try await settings.model.saveOpenAI(
                key: key, baseURL: "https://other.example", version: nil, consentEndpoint: nil,
                unchangedSince: keys.revision(of: .openAI)
            )
        }

        settings.storage.saveErrors[.openAIAPI] = .invalidOwnerEdit
        try? await save("new-value")
        XCTAssertEqual(addressDuringWrite, AIProviderFactory.interruptedAddress)
        try await assertSaved(key: "old-value", address: nil, "refused write")

        settings.storage.saveErrors = [:]
        try await save("new-value")
        XCTAssertEqual(addressDuringWrite, AIProviderFactory.interruptedAddress)
        try await assertSaved(key: "new-value", address: "https://other.example", "saved")

        try await save("newer-value")
        XCTAssertEqual(addressDuringWrite, "https://other.example", "The address does not change")

        settings.model.openAIApiKey = "newer-value"
        do {
            _ = try await settings.model.resetOpenAIBaseURL()
            XCTFail("Resetting must not send the saved key to OpenAI")
        } catch let AIProviderError.invalidConfiguration(detail) {
            XCTAssertFalse(detail.contains("newer-value"))
        }
        try await assertSaved(key: "newer-value", address: "https://other.example", "reset")
    }

    func testKeyDeletedDuringItsTestStaysDeleted() async throws {
        let settings = try makeSettings(values: [.anthropicAPI: "old-value"])
        let keys = settings.model.keyManager
        do {
            _ = try await settings.model.validateAndSaveKey(key: "old-value", for: .anthropic) { _ in
                try await keys.deleteAPIKey(for: .anthropic)
                return true
            }
            XCTFail("The deletion came later, so it must win")
        } catch {
            XCTAssertTrue(error is StoredKeyChangedError)
        }
        XCTAssertNil(settings.storage.value(for: .anthropicAPI))
    }

    func testWithdrawnHTTPConsentHoldsInEveryWindow() async throws {
        preserveDefaults(Self.openAIAddressKeys)
        let endpoint = "http://provider.example"
        let settings = try makeSettings(on: [.customEndpoint])
        let keys = settings.model.keyManager
        let other = try makeSettings(on: [.customEndpoint], keyManager: keys)
        UserDefaults.standard.set(endpoint, forKey: "customBaseURLOpenAI")
        UserDefaults.standard.set(endpoint, forKey: "openAIHTTPConsentEndpoint")
        try CustomProviderConfiguration.save(.init(
            url: endpoint, defaultModel: "test", headers: [:], name: "Custom", httpCredentialConsentEndpoint: endpoint
        ))
        for model in [settings.model, other.model] {
            model.openAIBaseURL = endpoint
            model.openAIHTTPConsentEndpoint = endpoint
            model.loadCustomProviderConfiguration()
            XCTAssertEqual(model.customProviderHTTPConsentEndpoint, endpoint)
        }
        let revision = await keys.revision(of: .openAI)

        await expect(other.model.$openAIHTTPConsentEndpoint, toBecome: nil) {
            settings.model.setOpenAIHTTPConsent(nil)
        }
        XCTAssertEqual(other.model.openAIBaseURL, endpoint, "Only the consent is withdrawn")
        await expect(other.model.$customProviderHTTPConsentEndpoint, toBecome: nil) {
            try? settings.model.setCustomProviderHTTPConsent(nil)
        }

        // A test that began before the withdrawal ends now.
        do {
            try await other.model.saveOpenAI(
                key: "fixture-value", baseURL: endpoint, version: nil, consentEndpoint: endpoint, unchangedSince: revision
            )
            XCTFail("The save carries the withdrawn consent")
        } catch {
            XCTAssertTrue(error is StoredKeyChangedError)
        }
        XCTAssertNil(UserDefaults.standard.string(forKey: "openAIHTTPConsentEndpoint"))
    }

    // MARK: - Compatible backends

    func testBackendAddressIsSavedOnlyWithItsKey() async throws {
        let backends = try makeBackendStore()
        let settings = try makeSettings(on: [.compatibleBackends], backendStore: backends.store)
        let model = settings.model
        try await model.saveCompatibleBackend(.custom, address: "https://first.example", secret: "first-value")

        do {
            try await model.saveCompatibleBackend(.custom, address: "https://second.example", secret: " ")
            XCTFail("The saved key was entered for another address")
        } catch AIProviderError.invalidConfiguration {}
        XCTAssertEqual(backends.store.config(for: .custom).baseURL, "https://first.example")

        var addressDuringWrite: String?
        backends.storage.beforeSave = { addressDuringWrite = backends.store.config(for: .custom).baseURL }
        backends.storage.saveErrors[.claudeCompatibleCustomAPIKey] = .invalidOwnerEdit
        try? await model.saveCompatibleBackend(.custom, address: "https://second.example", secret: "second-value")
        XCTAssertEqual(addressDuringWrite, AIProviderFactory.interruptedAddress)
        XCTAssertEqual(backends.store.config(for: .custom).baseURL, "https://first.example")

        backends.storage.saveErrors = [:]
        try await model.saveCompatibleBackend(.custom, address: "https://second.example", secret: "second-value")
        XCTAssertEqual(backends.store.config(for: .custom).baseURL, "https://second.example")
        XCTAssertEqual(backends.storage.value(for: .claudeCompatibleCustomAPIKey), "second-value")

        model.resetCompatibleBackendPreset(.custom)
        XCTAssertEqual(backends.store.config(for: .custom).baseURL, "https://second.example", "The key was entered for it")
    }

    func testOnlyABackendThatWasSetUpIsReadAtLaunch() async throws {
        let backends = try makeBackendStore()
        let settings = try makeSettings(on: [.compatibleBackends], backendStore: backends.store)
        await settings.model.loadCompatibleBackendState()
        XCTAssertEqual(backends.storage.calls.count, 0)

        try await backends.store.saveSecret("fixture-value", address: "https://api.example", for: .kimi)
        await settings.model.loadCompatibleBackendState()
        XCTAssertEqual(backends.storage.calls.filter { $0.operation == .get }.map(\.account), [.claudeCompatibleKimiAPIKey])
        XCTAssertTrue(settings.model.compatibleBackendHasSecret(.kimi))
    }

    private func makeBackendStore() throws -> (store: ClaudeCodeCompatibleBackendStore, storage: TestSecureStorageBackend) {
        let suiteName = "ProviderFeatureSwitchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let storage = TestSecureStorageBackend()
        return (.init(defaults: defaults, secureService: SecureKeysService(secureStorage: storage)), storage)
    }

    private static let openAIAddressKeys = ["customBaseURLOpenAI", "customOpenAIVersionOverride", "openAIHTTPConsentEndpoint"]

    /// `nil` if the provider no longer keeps its key under this name.
    private func key(of provider: AIProvider) -> String? {
        Mirror(reflecting: provider).children.first { $0.label == "cachedApiKey" }?.value as? String
    }

    /// Every provider is switched off unless it is listed.
    private func makeSettings(
        on: Set<OptionalFeature> = [],
        values: [SecureStorageAccount: String] = [:],
        keyManager: KeyManager? = nil,
        backendStore: ClaudeCodeCompatibleBackendStore = .shared,
        devinInstalled: @escaping @MainActor () -> Bool = { false }
    ) throws -> Settings {
        // Loading the Z.AI key updates GLM's flag. A saved custom endpoint would be contacted.
        preserveDefaults([
            ClaudeCodeGLMIntegration.configuredDefaultsKey,
            ClaudeCodeCompatibleBackendStore.shared.configuredDefaultsKey(for: .glmZAI),
            "CustomProviderConfig"
        ])
        UserDefaults.standard.removeObject(forKey: "CustomProviderConfig")

        let (store, cleanup) = try makeStore()
        store.setFeatures(everyProvider(false).merging(on.map { ($0, true) }) { $1 })
        let storage = TestSecureStorageBackend(values: values)
        let keys = keyManager ?? KeyManager(secureService: SecureKeysService(secureStorage: storage))
        let model = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: devinInstalled,
            featureSettings: store,
            compatibleBackendStore: backendStore
        )
        addTeardownBlock { @MainActor in
            model.prepareForWindowClose()
            cleanup()
        }
        return Settings(model: model, store: store, storage: storage)
    }

    private func everyProvider(_ isOn: Bool) -> [OptionalFeature: Bool] {
        Dictionary(uniqueKeysWithValues: OptionalFeature.allCases.filter(\.isProvider).map { ($0, isOn) })
    }

    private func preserveDefaults(_ keys: [String]) {
        let saved = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        addTeardownBlock {
            for (key, value) in saved {
                UserDefaults.standard.set(value, forKey: key)
            }
        }
    }

    /// Makes a change and waits for the view model to publish its result.
    private func expect<Value: Equatable>(
        _ publisher: Published<Value>.Publisher,
        toBecome value: Value,
        after change: () -> Void
    ) async {
        let reached = expectation(description: "\(value)")
        reached.assertForOverFulfill = false
        let subscription = publisher.dropFirst().sink { if $0 == value { reached.fulfill() } }
        change()
        await fulfillment(of: [reached], timeout: 5)
        subscription.cancel()
    }

    private func makeStore() throws -> (GlobalSettingsStore, () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProviderFeatureSwitchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suiteName = "ProviderFeatureSwitchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        )
        return (store, {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        })
    }
}
