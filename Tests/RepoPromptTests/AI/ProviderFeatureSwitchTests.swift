import Combine
import Foundation
import MCP
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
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
        func detect(_ evidence: [OptionalFeature: Bool]) -> AgentModelCatalog.AvailabilityContext {
            .detect(
                features: OptionalFeatureSnapshot(evidence: evidence),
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
        let off = detect([:])
        XCTAssertFalse(off.openCodeAvailable || off.devinAvailable || off.zaiConfigured || off.kimiConfigured)
        XCTAssertFalse(off.customClaudeCompatibleConfigured)
        XCTAssertTrue(off.claudeCodeAvailable && off.codexAvailable)
        XCTAssertEqual(devinChecks.value, 0)
        XCTAssertEqual(backendChecks.value, 0)

        let on = detect([.openCode: true, .devin: true, .compatibleBackends: true])
        XCTAssertTrue(on.openCodeAvailable && on.devinAvailable && on.zaiConfigured && on.kimiConfigured)
        XCTAssertTrue(on.customClaudeCompatibleConfigured)
        XCTAssertEqual(devinChecks.value, 1)
        XCTAssertEqual(backendChecks.value, 3)
    }

    func testMaskHidesOnlyProvidersThatAreOff() {
        let everything = AgentProviderKind.allCases.reduce(AgentModelCatalog.AvailabilityContext.none) {
            $0.assumingAvailable($1)
        }
        let everyProvider = Dictionary(uniqueKeysWithValues: OptionalFeature.allCases.map { ($0, true) })
        XCTAssertEqual(everything.masked(by: OptionalFeatureSnapshot(evidence: everyProvider)), everything)

        let masked = everything.masked(by: OptionalFeatureSnapshot())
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

    func testLockedKeychainSavesNothingAndBehavesAsOn() async throws {
        let features: Set<OptionalFeature> = [.openRouter, .azure, .otherHTTP]
        let settings = try makeSettings(undecided: features)
        for account in [.openRouterAPI, .azureAPI] + Self.otherHTTPAccounts {
            settings.storage.getErrors[account] = .interactionNotAllowed
        }
        await settings.model.loadAllKeys()
        for feature in features {
            XCTAssertNil(settings.store.storedFeatureChoice(feature), "\(feature)")
            XCTAssertTrue(settings.store.optionalFeatures().isOn(feature), "\(feature)")
        }
    }

    func testOtherHTTPIsSavedOffOnlyWhenEveryKeyIsAbsent() async throws {
        let oneUnreadable = try makeSettings(undecided: [.otherHTTP])
        oneUnreadable.storage.getErrors[.groqAPI] = .interactionNotAllowed
        await oneUnreadable.model.loadAllKeys()
        XCTAssertNil(oneUnreadable.store.storedFeatureChoice(.otherHTTP))
        XCTAssertTrue(oneUnreadable.store.optionalFeatures().isOn(.otherHTTP))

        let allAbsent = try makeSettings(undecided: [.openRouter, .azure, .otherHTTP])
        await allAbsent.model.loadAllKeys()
        for feature in [OptionalFeature.openRouter, .azure, .otherHTTP] {
            XCTAssertEqual(allAbsent.store.storedFeatureChoice(feature), false, "\(feature)")
        }

        let oneFound = try makeSettings(undecided: [.otherHTTP], values: [.ollamaURL: "http://ollama.test"])
        await oneFound.model.loadAllKeys()
        XCTAssertEqual(oneFound.store.storedFeatureChoice(.otherHTTP), true)
        XCTAssertEqual(oneFound.model.ollamaURL, "http://ollama.test")
        XCTAssertEqual(oneFound.reads().filter { $0 == .ollamaURL }.count, 1)
    }

    /// Applied directly, because loading a found OpenRouter key would fetch its models.
    func testStoredKeyKeepsItsProviderOn() throws {
        let settings = try makeSettings(undecided: [.openRouter])
        settings.model.applyStoredCredentials([.openRouter: .found("key")])
        XCTAssertEqual(settings.store.storedFeatureChoice(.openRouter), true)
        XCTAssertEqual(settings.model.openRouterApiKey, "key")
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

    func testDevinIsLookedForUnlessItWasSwitchedOff() throws {
        let diskChecks = Counter()
        let installed: @MainActor () -> Bool = {
            diskChecks.add()
            return true
        }
        let off = try makeSettings(devinInstalled: installed)
        XCTAssertEqual(diskChecks.value, 0)
        XCTAssertFalse(off.store.optionalFeatures().isOn(.devin))

        let undecided = try makeSettings(undecided: [.devin], devinInstalled: installed)
        XCTAssertEqual(diskChecks.value, 1)
        XCTAssertTrue(undecided.store.optionalFeatures().isOn(.devin))
        XCTAssertNil(undecided.store.storedFeatureChoice(.devin))
    }

    // MARK: - Fixtures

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

    /// Every provider is switched off unless it is listed. An undecided provider has no saved choice.
    private func makeSettings(
        on: Set<OptionalFeature> = [],
        undecided: Set<OptionalFeature> = [],
        values: [SecureStorageAccount: String] = [:],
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
        store.setFeatures(everyProvider(false).filter { !undecided.contains($0.key) }.merging(on.map { ($0, true) }) { $1 })
        let storage = TestSecureStorageBackend(values: values)
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: storage))
        let model = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: devinInstalled,
            featureSettings: store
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
