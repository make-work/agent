import AppKit
import Combine
import Foundation
import MCP
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
@testable import RepoPromptFoundation
import RepoPromptHTTPProviders
@testable import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import SwiftUI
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

    /// Answers key tests without a request.
    private final class StubbedQueries: AIQueriesService {
        var testResult: () -> Bool = { false }

        var pending: HeldResponse?
        let generalProbes = Counter()

        override func testGroqAPI(with _: String? = nil) async throws -> Bool {
            testResult()
        }

        override func testZAIAPI(with _: String? = nil) async throws -> Bool {
            guard let pending else { return false }
            await pending.wait()
            return true
        }

        override func probeZAIKey(_ key: String, endpoint: ZAIProvider.Endpoint) async throws -> Bool {
            if endpoint == .generalAPI {
                generalProbes.add()
                return false
            }
            await pending?.wait()
            return testResult()
        }

        override func testOpenAIAPI(
            with _: String? = nil, baseURL _: String? = nil, httpCredentialConsentEndpoint _: String? = nil
        ) async throws -> Bool {
            testResult()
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
        turn(.glmZAI, on: false)
        await assertDisabled(.glmZAI) {
            _ = try await resolver.resolve(variant: .glm, requestedModel: nil)
        }
        XCTAssertEqual(reads.value, 0)

        turn(.claudeCode, on: true)
        _ = try await resolver.resolve(variant: .standard, requestedModel: nil)
        XCTAssertEqual(reads.value, 0)

        turn(.glmZAI, on: true)
        _ = try await resolver.resolve(variant: .glm, requestedModel: nil)
        XCTAssertEqual(reads.value, 1)
    }

    private actor RefusedConfig: ClaudeCLIConfigPreparing {
        func prepareClaudeEmptyLaunchConfig() throws -> any ClaudeCLIConfigLease {
            XCTFail("A revoked backend reached launch preparation")
            throw CancellationError()
        }
    }

    func testCompatibleProbeRequiresTheSamePermissionThroughLaunchAndPublication() async throws {
        enum Change: CaseIterable { case none, duringBinaryCheck, duringSecretRead, windowClosed, afterLaunch }
        preserveDefaults([ClaudeCodeCompatibleBackendStore.configsDefaultsKey])
        for change in Change.allCases {
            let settings = try makeSettings(on: [.customClaudeCompatible])
            let model = settings.model
            var config = ClaudeCodeCompatibleBackendID.custom.defaultPreset
            config.baseURL = "https://backend.example"
            config.isEnabled = true
            model.saveCompatibleBackendConfig(config)
            model.compatibleBackendSecretPresence[.custom] = true
            var launches = 0
            let result = await model.testCompatibleBackendConnection(.custom, binaryStatus: {
                if change == .duringBinaryCheck { settings.store.setFeatures([.customClaudeCompatible: false]) }
                return true
            }) { validate in
                XCTAssertNotEqual(change, .duringBinaryCheck)
                try validate()
                if change == .duringSecretRead {
                    // Another window changes the store while this view still has the old config.
                    let store = model.compatibleBackendStore
                    let resolver = ClaudeCodeLaunchEnvironmentResolver(zaiKeyProvider: { nil }, backendSecretProvider: { id in
                        var latest = store.config(for: id)
                        latest.isEnabled = false
                        store.saveConfig(latest)
                        return "fixture"
                    })
                    let provider = ClaudeCodeProvider(configService: RefusedConfig(), makeLaunchResolver: { resolver })
                    return try await provider.testCompatibleBackendConnection(
                        variant: .customCompatible, requestedModel: { nil }, validateLaunch: validate
                    )
                }
                if change == .windowClosed { model.prepareForWindowClose() }
                try validate()
                launches += 1
                if change == .afterLaunch {
                    settings.store.setFeatures([.customClaudeCompatible: false])
                    settings.store.setFeatures([.customClaudeCompatible: true])
                }
                return true
            }
            XCTAssertEqual(launches, change == .none || change == .afterLaunch ? 1 : 0, "\(change)")
            XCTAssertEqual(result.isSuccess, change == .none, "\(change)")
            XCTAssertEqual(model.compatibleBackendLastTestResult[.custom] != nil, change == .none, "\(change)")
        }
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
        XCTAssertFalse(off.claudeCodeAvailable || off.codexAvailable || off.antigravityAvailable)
        XCTAssertEqual(devinChecks.value, 0)
        XCTAssertEqual(backendChecks.value, 0)

        let single = detect([.kimiCode])
        XCTAssertTrue(single.kimiConfigured)
        XCTAssertFalse(single.zaiConfigured || single.customClaudeCompatibleConfigured || single.claudeCodeAvailable)
        XCTAssertEqual(backendChecks.value, 1)

        let on = detect([.openCode, .devin, .glmZAI, .kimiCode, .customClaudeCompatible])
        XCTAssertTrue(on.openCodeAvailable && on.devinAvailable && on.zaiConfigured && on.kimiConfigured)
        XCTAssertTrue(on.customClaudeCompatibleConfigured)
        XCTAssertEqual(devinChecks.value, 1)
        XCTAssertEqual(backendChecks.value, 4)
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

    func testExternalCreationRechecksTheConnectorDespiteCachedAvailability() throws {
        let document = Data(#"{"version":1,"op":"create_session","idempotency_key":"\#(UUID())","workspace_id":"\#(UUID())"}"#.utf8)
        let request = try JSONDecoder().decode(ExternalSessionCreation.Request.self, from: document)
        let availability = AgentModelCatalog.AvailabilityContext.none.assumingAvailable(.cursor)
        func selection() -> ExternalSessionModel? {
            ExternalSessionModel.resolve(request, preferredAgent: .cursor, preferredModel: AgentModel.cursorAuto.rawValue, availability: availability)
        }
        turn(.cursor, on: true)
        XCTAssertEqual(selection()?.agent, .cursor)
        turn(.cursor, on: false)
        XCTAssertNil(selection())
        for agent in [AgentProviderKind.claudeCodeGLM, .kimiCode, .customClaudeCompatible] {
            try turn(XCTUnwrap(agent.optionalFeature), on: false)
            XCTAssertNil(ExternalSessionModel.resolve(
                request, preferredAgent: agent, preferredModel: "saved", availability: availability.assumingAvailable(agent)
            ))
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
        // Settings models left over from other tests follow the shared switches and would clear the flag.
        turn(.glmZAI, on: false)
        turn(.otherHTTP, on: false)
        let settings = try makeSettings(on: [.glmZAI], values: [.zAIAPI: "zai-key"])
        ClaudeCodeGLMIntegration.setConfigured(false)
        await settings.model.loadAllKeys()
        XCTAssertEqual(settings.reads().filter(Self.otherHTTPAccounts.contains), [.zAIAPI])
        XCTAssertTrue(ClaudeCodeGLMIntegration.isConfigured())
        XCTAssertEqual(settings.model.zaiApiKey, "")
        XCTAssertFalse(settings.model.isZaiKeyValid)

        // Neither a key nobody may read nor one that cannot be read means "not configured".
        let bothOff = try makeSettings(on: [.kimiCode], values: [.zAIAPI: "zai-key"])
        await bothOff.model.loadAllKeys()
        XCTAssertFalse(bothOff.reads().contains(.zAIAPI))
        XCTAssertTrue(ClaudeCodeGLMIntegration.isConfigured())

        let unreadable = try makeSettings(on: [.glmZAI])
        unreadable.storage.getErrors[.zAIAPI] = .interactionNotAllowed
        await unreadable.model.loadAllKeys()
        XCTAssertTrue(ClaudeCodeGLMIntegration.isConfigured())
    }

    func testAPIKeyValidationCannotActivateOtherProviders() async throws {
        let calls = Counter()
        let settings = try makeSettings(queries: {
            let queries = StubbedQueries(keyManager: $0)
            queries.testResult = {
                calls.add()
                return false
            }
            return queries
        })
        settings.model.groqApiKey = "typed"
        let direct = try await settings.model.validateGroqKey()
        let wrapped = try await settings.model.validateAndSaveKey(key: "typed", for: .groq) {
            calls.add()
            return false
        }
        XCTAssertFalse(direct)
        XCTAssertFalse(wrapped)
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(settings.store.storedFeatureChoice(.otherHTTP), false)
        settings.store.setFeatures([.otherHTTP: true])
        let failed = try await settings.model.validateGroqKey()
        XCTAssertFalse(failed)
        XCTAssertEqual(calls.value, 1)
        XCTAssertNil(settings.storage.value(for: .groqAPI))
    }

    func testDisabledAPISetupRefusesValidationBeforeReadingOrSavingKeys() async throws {
        let settings = try makeSettings()
        let azure = try await settings.model.validateAzureSettings()
        let custom = try await settings.model.validateCustomProvider()
        let router = try await settings.model.validateOpenRouterKey()
        XCTAssertFalse(azure || custom || router)
        XCTAssertTrue(settings.storage.calls.isEmpty)
        XCTAssertTrue(settings.model.providersOn.isEmpty)
    }

    func testDisconnectDuringAPIValidationPreservesSavedCredential() async throws {
        let settings = try makeSettings(on: [.otherHTTP], values: [.ollamaURL: "http://saved.test"])
        settings.model.ollamaURL = "http://replacement.test"
        let saved = try await settings.model.validateAndSaveKey(key: "http://replacement.test", for: .ollama) {
            settings.store.setFeatures([.otherHTTP: false])
            return true
        }
        XCTAssertFalse(saved)
        XCTAssertEqual(settings.store.storedFeatureChoice(.otherHTTP), false)
        XCTAssertEqual(settings.storage.value(for: .ollamaURL), "http://saved.test")
    }

    func testGLMValidationSavesSharedKeyWithoutEnablingOtherHTTP() async throws {
        let settings = try makeSettings(on: [.glmZAI], queries: {
            let queries = StubbedQueries(keyManager: $0)
            queries.testResult = { true }
            return queries
        })
        settings.model.zaiApiKey = "glm-key"
        let saved = try await settings.model.validateZAICodingPlanKey()
        XCTAssertTrue(saved)
        XCTAssertEqual(settings.storage.value(for: .zAIAPI), "glm-key")
        XCTAssertTrue(settings.model.compatibleBackendHasSecret(.glmZAI))
        XCTAssertFalse(settings.model.isZaiKeyValid)
        XCTAssertTrue(settings.model.availableZAIModels.isEmpty)
        XCTAssertEqual(settings.store.storedFeatureChoice(.otherHTTP), false)
    }

    func testStaleKeyValidationCannotReplaceSavedCredential() async throws {
        enum Change: CaseIterable { case disconnectAndReenable, edit, supersede, close, cancel }
        for change in Change.allCases {
            let reply = HeldResponse()
            let settings = try makeSettings(on: [.otherHTTP], values: [.zAIAPI: "old"], queries: {
                let queries = StubbedQueries(keyManager: $0)
                queries.pending = reply
                return queries
            })
            settings.model.zaiApiKey = "replacement"
            let check = Task { try await settings.model.validateZAIKey() }
            await fulfillment(of: [reply.started], timeout: 5)
            switch change {
            case .disconnectAndReenable:
                settings.store.setFeatures([.otherHTTP: false])
                settings.store.setFeatures([.otherHTTP: true])
            case .edit: settings.model.zaiApiKey = "changed"
            case .supersede:
                let queries = try XCTUnwrap(settings.model.aiQueriesService as? StubbedQueries)
                queries.pending = nil
                let newer = try await settings.model.validateZAIKey()
                XCTAssertFalse(newer)
            case .close: settings.model.prepareForWindowClose()
            case .cancel: check.cancel()
            }
            reply.answer.finish()
            let saved = try await check.value
            XCTAssertFalse(saved, "\(change)")
            XCTAssertTrue(settings.model.isOn(.otherHTTP))
            XCTAssertEqual(settings.storage.value(for: .zAIAPI), "old", "\(change)")
        }
    }

    func testCustomModelIsSavedByAnEndpointThatRefusesAnOutputLimit() async throws {
        preserveDefaults(["CustomProviderConfig", "customProviderUserModel"])
        let server = try CompletionServer()
        defer { server.stop() }
        let model = try makeSettings(on: [.customEndpoint]).model
        model.customProviderURL = "http://127.0.0.1:\(server.port)/v1"
        model.customProviderApiKey = ""
        model.customProviderUserModel = "mine"
        let saved = try await model.validateCustomProvider()
        XCTAssertTrue(saved)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: server.body) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "mine")
        XCTAssertEqual(body.keys.filter { $0.hasPrefix("max_") }, [])
    }

    /// Answers local chat requests, refusing any that carries an output limit.
    private final class CompletionServer: @unchecked Sendable {
        let port: UInt16
        private let listener: Int32
        private let received = OSAllocatedUnfairLock(initialState: Data())

        var body: Data {
            received.withLock { $0 }
        }

        init() throws {
            let listener = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let isListening = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0
                }
            }
            guard isListening else {
                if listener >= 0 { close(listener) }
                throw POSIXError(.EADDRNOTAVAIL)
            }
            self.listener = listener
            port = UInt16(bigEndian: address.sin_port)
            Thread.detachNewThread { [self] in while answer() {} }
        }

        func stop() {
            shutdown(listener, SHUT_RDWR)
            close(listener)
        }

        /// False once the server has stopped.
        private func answer() -> Bool {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return false }
            defer { close(connection) }
            var request = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(connection, &buffer, buffer.count)
                guard count > 0 else { return true }
                request.append(contentsOf: buffer.prefix(count))
                guard let end = request.range(of: Data("\r\n\r\n".utf8)) else { continue }
                let head = String(decoding: request[..<end.lowerBound], as: UTF8.self).lowercased()
                let length = head.components(separatedBy: "content-length:").last
                    .flatMap { Int($0.drop(while: \.isWhitespace).prefix(while: \.isNumber)) } ?? 0
                guard request.count - end.upperBound >= length else { continue }
                received.withLock { $0 = Data(request[end.upperBound...]) }
                break
            }
            let isLimited = String(decoding: body, as: UTF8.self).contains("max_")
            let reply = #"{"id":"1","object":"chat.completion","created":1,"model":"mine","choices":[{"index":0,"message":{"role":"assistant","content":"Hello"},"finish_reason":"stop"}]}"#
            let response = "HTTP/1.1 \(isLimited ? "400 Bad Request" : "200 OK")\r\nContent-Type: application/json\r\nContent-Length: \(reply.utf8.count)\r\nConnection: close\r\n\r\n\(reply)"
            _ = response.withCString { write(connection, $0, strlen($0)) }
            return true
        }
    }

    func testCustomProbeCannotPublishAKeyForAnotherEndpoint() async throws {
        let settings = try makeSettings(on: [.customEndpoint], values: [.customProviderAPI: "old"])
        let model = settings.model
        model.customProviderURL = "https://first.invalid"
        model.customProviderApiKey = "replacement"
        model.customProviderUserModel = ""
        let reply = HeldResponse()
        let check = Task { try await model.validateCustomProvider(httpClient: reply) }
        await fulfillment(of: [reply.started], timeout: 5)
        model.customProviderURL = "https://second.invalid"
        reply.answer.finish()
        let saved = try await check.value
        XCTAssertFalse(saved)
        XCTAssertEqual(settings.storage.value(for: .customProviderAPI), "old")
        XCTAssertEqual(model.customProviderApiKey, "replacement")
        XCTAssertTrue(model.availableCustomModels.isEmpty)
        XCTAssertNil(try? CustomProviderConfiguration.load())
    }

    func testCodingPlanDiagnosticRequiresContinuousGeneralAPIConsent() async throws {
        enum Scenario: CaseIterable { case off, disabledDuringProbe, reenabled, codingPlanOff, cancelled, enabled }
        for scenario in Scenario.allCases {
            let reply = HeldResponse()
            let settings = try makeSettings(on: scenario == .off ? [.glmZAI] : [.glmZAI, .otherHTTP], queries: {
                let queries = StubbedQueries(keyManager: $0)
                queries.pending = reply
                return queries
            })
            let queries = try XCTUnwrap(settings.model.aiQueriesService as? StubbedQueries)
            settings.model.zaiApiKey = "fixture"
            let check = Task { try await settings.model.validateZAICodingPlanKey() }
            await fulfillment(of: [reply.started], timeout: 5)
            if scenario == .disabledDuringProbe || scenario == .reenabled { settings.store.setFeatures([.otherHTTP: false]) }
            if scenario == .reenabled { settings.store.setFeatures([.otherHTTP: true]) }
            if scenario == .codingPlanOff { settings.store.setFeatures([.glmZAI: false]) }
            if scenario == .cancelled { check.cancel() }
            reply.answer.finish()
            let saved = try await check.value
            XCTAssertFalse(saved)
            XCTAssertEqual(queries.generalProbes.value, scenario == .enabled ? 1 : 0)
            XCTAssertNil(settings.storage.value(for: .zAIAPI))
        }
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

    func testCustomProviderRejectsAReadOvertakenByReplacement() async throws {
        preserveDefaults(["CustomProviderConfig"])
        turn(.customEndpoint, on: true)
        let read = expectation(description: "old credential read")
        let release = DispatchSemaphore(value: 0)
        let storage = TestSecureStorageBackend(values: [.customProviderAPI: "old"])
        storage.afterGet = {
            read.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: storage))
        let pool = DisposableProviderPool(keyManager: keys)
        try CustomProviderConfiguration.save(.init(url: "https://old.invalid", defaultModel: "old", headers: [:], name: "Custom"))
        let pending = Task { _ = try await pool.createProvider(for: .customProviderUser(name: "model")) }
        await fulfillment(of: [read], timeout: 5)
        let new = try CustomProviderConfiguration(url: "https://new.invalid", defaultModel: "new", headers: [:], name: "Custom")
        try await CustomProviderConfiguration.save(new, apiKey: "replacement", keyManager: keys)
        release.signal()
        do {
            try await pending.value
            XCTFail("An old request must not move to the new endpoint")
        } catch AIProviderError.providerNotConfigured {}
        let fresh = try await pool.createProvider(for: .customProvider(name: "new", provider: "Custom", model: "new"))
        assertCustomProvider(fresh, url: new.url, key: "replacement")
    }

    func testCustomMetadataCannotRestoreAnEndpointDuringReplacement() async throws {
        turn(.customEndpoint, on: true)
        let writing = expectation(description: "new key write admitted")
        let release = DispatchSemaphore(value: 0)
        let storage = TestSecureStorageBackend(values: [.customProviderAPI: "old"]) {
            writing.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: storage))
        let model = try makeSettings(on: [.customEndpoint], keyManager: keys).model
        let old = try CustomProviderConfiguration(url: "https://old.invalid", defaultModel: "old", headers: [:], name: "Custom")
        try CustomProviderConfiguration.save(old)
        model.customProviderURL = old.url
        await model.toggleCustomModel("old")
        XCTAssertEqual(try CustomProviderConfiguration.load().enabledModels, ["old"])

        let new = try CustomProviderConfiguration(url: "https://new.invalid", defaultModel: "new", headers: [:], name: "Custom")
        let save = Task { try await CustomProviderConfiguration.save(new, apiKey: "replacement", keyManager: keys) }
        await fulfillment(of: [writing], timeout: 5)
        let started = expectation(description: "metadata edit and provider creation started")
        started.expectedFulfillmentCount = 2
        let edit = Task {
            started.fulfill()
            await model.toggleCustomModel("old")
        }
        let creation = Task {
            started.fulfill()
            let provider = try await AIProviderFactory.createProvider(for: .customProvider, keyManager: keys)
            assertCustomProvider(provider, url: new.url, key: "replacement")
        }
        await fulfillment(of: [started], timeout: 5)
        release.signal()
        try await save.value
        await edit.value
        await model.toggleCustomModel("old")
        XCTAssertEqual(try CustomProviderConfiguration.load(), new)
        try await creation.value
    }

    func testCustomFactoryPreservesKeylessAndLegacyHTTPBoundaries() async throws {
        preserveDefaults(["CustomProviderConfig"])
        turn(.customEndpoint, on: true)
        let storage = TestSecureStorageBackend()
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: storage))
        let pool = DisposableProviderPool(keyManager: keys)
        let model = AIModel.customProviderUser(name: "fixture")
        let url = "http://provider.invalid"
        try CustomProviderConfiguration.save(.init(url: url, defaultModel: "fixture", headers: [:], name: "Custom"))
        let keyless = try await pool.createProvider(for: model)
        assertCustomProvider(keyless, url: url, key: "")
        do {
            _ = try await AIProviderFactory.createProvider(for: .customProvider, keyManager: keys)
            XCTFail("The strict factory still requires a key")
        } catch AIProviderError.missingAPIKey {}
        for headers in [["X-Custom": "fixture"], [:]] {
            if headers.isEmpty { try await keys.saveAPIKey("fixture", for: .customProvider) }
            try CustomProviderConfiguration.save(.init(url: url + "/v1", defaultModel: "fixture", headers: headers, name: "Custom"))
            do {
                _ = try await pool.createProvider(for: model)
                XCTFail("Legacy HTTP credentials require consent")
            } catch ProviderEndpointConsent.ValidationError.consentRequired {}
        }
        let approved = try CustomProviderConfiguration(url: url + "/v1", defaultModel: "fixture", headers: [:], name: "Custom", httpCredentialConsentEndpoint: url)
        try CustomProviderConfiguration.save(approved)
        let legacy = try await pool.createProvider(for: model)
        XCTAssertTrue(legacy is OpenAIProvider)
        try await CustomProviderConfiguration.revokeHTTPConsent(keyManager: keys)
        do {
            _ = try await AIProviderFactory.createProvider(for: .customProvider, keyManager: keys)
            XCTFail("A saved key cannot restore revoked consent")
        } catch ProviderEndpointConsent.ValidationError.consentRequired {}
    }

    func testSavedCustomOutputLimitStillLoadsAndIsNotSent() async throws {
        preserveDefaults(["CustomProviderConfig"])
        turn(.customEndpoint, on: true)
        let pool = DisposableProviderPool(keyManager: KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())))
        for (url, usesSharedProvider) in [("https://provider.invalid", false), ("https://provider.invalid/v1", true)] {
            for limit in ["", #","maxTokens":0"#, #","maxTokens":1024"#] {
                let saved = #"{"url":"\#(url)","defaultModel":"mine","headers":{},"name":"Custom","enabledModels":[]\#(limit)}"#
                UserDefaults.standard.set(Data(saved.utf8), forKey: "CustomProviderConfig")
                let provider = try await pool.createProvider(for: .customProviderUser(name: "mine"))
                XCTAssertEqual(provider is OpenAIProvider, usesSharedProvider)
                let configured = try XCTUnwrap(Mirror(reflecting: provider).children.first { $0.label == "configuredMaxTokens" })
                XCTAssertNil(configured.value as? Int)
            }
        }
    }

    private func assertCustomProvider(_ provider: AIProvider, url: String, key: String) {
        XCTAssertTrue(provider is CustomOpenAIProvider)
        let fields = Mirror(reflecting: provider).children
        XCTAssertEqual(fields.first { $0.label == "baseURL" }?.value as? String, url)
        XCTAssertTrue(fields.first { $0.label == "apiKey" }?.value as? String == key)
    }

    func testReenableInAnotherWindowDuringCustomKeySaveDiscoversOnlyTheNewPair() async throws {
        let writing = expectation(description: "key write admitted")
        let release = DispatchSemaphore(value: 0)
        let storage = TestSecureStorageBackend(values: [.customProviderAPI: "old"]) {
            writing.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: storage))
        let writer = try makeSettings(on: [.customEndpoint], keyManager: keys)
        let discovery = HeldResponse { request in
            XCTAssertEqual(request.url?.host, "new.invalid")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer replacement")
        }
        let reader = try makeSettings(on: [.customEndpoint], keyManager: keys, endpointModelClient: discovery, storedDataLoadBoundary: {
            // The old loader had already read the old URL here. Only now let the key change.
            release.signal()
        })
        try CustomProviderConfiguration.save(.init(url: "https://old.invalid", defaultModel: "old", headers: [:], name: "Custom"))
        writer.model.customProviderURL = "https://new.invalid"
        writer.model.customProviderApiKey = "replacement"
        writer.model.customProviderUserModel = ""
        let probe = HeldResponse()
        probe.answer.finish()
        let save = Task { try await writer.model.validateCustomProvider(httpClient: probe) }
        await fulfillment(of: [writing], timeout: 5)
        for window in [writer, reader] {
            window.store.setFeatures([.customEndpoint: false])
            window.model.applyProviderSwitches()
        }
        reader.store.setFeatures([.customEndpoint: true])
        await reader.model.loadAllKeys()
        let published = try await save.value
        XCTAssertFalse(published)
        await fulfillment(of: [discovery.started], timeout: 5)
        discovery.answer.finish()
        await reader.model.customModelsTask?.value
        XCTAssertEqual(reader.model.customProviderURL, "https://new.invalid")
        XCTAssertEqual(reader.model.customProviderApiKey, "replacement")
        XCTAssertEqual(reader.model.availableCustomModels, ["late"])
    }

    func testSupersededEndpointReadsCannotPublishOrStartDiscovery() async throws {
        let client = HeldResponse { _ in XCTFail("Unexpected discovery with stale credentials") }
        client.answer.finish()
        let settings = try makeSettings(on: [.customEndpoint, .azure], endpointModelClient: client)
        let model = settings.model
        let keys = model.keyManager
        let custom = try CustomProviderConfiguration(url: "https://old.invalid", defaultModel: "old", headers: [:], name: "Custom")
        let azure = try AzureOpenAIConfiguration(baseURL: XCTUnwrap(URL(string: "https://old.invalid")), apiKey: "old", apiVersion: "2025-04-01-preview")
        try await CustomProviderConfiguration.save(custom, apiKey: "old", keyManager: keys)
        try await keys.saveAPIKey(String(decoding: JSONEncoder().encode(azure), as: UTF8.self), for: .azure)
        for provider in [AIProviderType.customProvider, .azure] {
            let stale = await model.loadStoredAPIKey(for: provider, accessMode: .interactive)
            try await keys.deleteAPIKey(for: provider)
            model.publish(stale, for: provider)
        }
        XCTAssertTrue(model.customProviderApiKey.isEmpty && model.azureApiKey.isEmpty)
        XCTAssertNil(model.customModelsTask)
        XCTAssertNil(model.azureModelsTask)
    }

    #if DEBUG
        func testPendingSetupLoadsCustomAndAzureCredentialsWithoutSchedulingDiscovery() async throws {
            let azure = try AzureOpenAIConfiguration(baseURL: XCTUnwrap(URL(string: "https://azure.invalid")), apiKey: "azure-key", apiVersion: "2025-04-01-preview")
            let client = HeldResponse { _ in XCTFail("Setup must not dispatch endpoint discovery") }
            client.answer.finish()
            let model = try makeSettings(
                on: [.customEndpoint, .azure],
                values: [.customProviderAPI: "saved", .azureAPI: String(decoding: JSONEncoder().encode(azure), as: UTF8.self)],
                endpointModelClient: client
            ).model
            try CustomProviderConfiguration.save(.init(url: "https://saved.invalid", defaultModel: "default", headers: [:], name: "Custom"))
            await AgentOnboardingGate.$testSetupWait.withValue({ XCTFail("HTTP must not wait for Setup") }) {
                await model.loadStoredData { XCTAssertEqual(model.customProviderApiKey, "saved") }
                XCTAssertEqual(model.azureApiKey, "azure-key")
                XCTAssertTrue(model.hasLoadedStoredData)
                XCTAssertNil(model.customModelsTask)
                XCTAssertNil(model.azureModelsTask)
            }
            await model.loadStoredDataIfNeeded()
            XCTAssertNil(model.customModelsTask)
            XCTAssertNil(model.azureModelsTask)
        }

        func testPendingSetupSkipsBulkHTTPUntilFreshReloadWithReplacementKey() async throws {
            preserveDefaults(["customBaseURLOpenAI"])
            UserDefaults.standard.set("https://saved.invalid", forKey: "customBaseURLOpenAI")
            let calls = Counter()
            let client = HeldResponse { request in
                calls.add()
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer replacement")
            }
            let reader = try makeSettings(values: [.openAIAPI: "saved"], endpointModelClient: client).model
            let writer = try makeSettings(keyManager: reader.keyManager).model
            let setup = HeldResponse()
            try await AgentOnboardingGate.$testSetupWait.withValue({ await setup.wait() }) {
                await reader.loadStoredDataIfNeeded()
                XCTAssertEqual(reader.openAIApiKey, "saved")
                XCTAssertNil(reader.openAIModelsTask)
                try await writer.keyManager.saveAPIKey("replacement", for: .openAI)
            }
            setup.answer.finish()
            await reader.loadStoredDataIfNeeded()
            XCTAssertEqual(reader.openAIApiKey, "saved", "The other window must not overwrite a custom-address form")
            XCTAssertNil(reader.openAIModelsTask)
            XCTAssertEqual(calls.value, 0)

            await reader.loadStoredData { XCTAssertEqual(reader.openAIApiKey, "replacement") }
            let lookup = try XCTUnwrap(reader.openAIModelsTask)
            await fulfillment(of: [client.started], timeout: 2)
            client.answer.finish()
            await lookup.value
            XCTAssertEqual(calls.value, 1)
            XCTAssertEqual(reader.availableOpenAIModels, ["late"])
        }

        func testBulkLoadStartedDuringSetupSkipsHTTPWhenSetupFinishesDuringLaterKeyRead() async throws {
            preserveDefaults(["customBaseURLOpenAI"])
            UserDefaults.standard.set("https://saved.invalid", forKey: "customBaseURLOpenAI")
            let azure = try AzureOpenAIConfiguration(baseURL: XCTUnwrap(URL(string: "https://azure.invalid")), apiKey: "azure-key", apiVersion: "2025-04-01-preview")
            let client = HeldResponse { _ in XCTFail("A load started during Setup must not dispatch HTTP") }
            client.answer.finish()
            let reader = try makeSettings(
                on: [.customEndpoint, .azure],
                values: [.openAIAPI: "old", .customProviderAPI: "custom", .azureAPI: String(decoding: JSONEncoder().encode(azure), as: UTF8.self)],
                endpointModelClient: client
            )
            let model = reader.model
            let writer = try makeSettings(keyManager: model.keyManager).model
            try CustomProviderConfiguration.save(.init(url: "https://custom.invalid", defaultModel: "default", headers: [:], name: "Custom"))

            let readingAzure = expectation(description: "Azure read held after OpenAI and custom keys")
            let release = DispatchSemaphore(value: 0)
            reader.storage.afterGet = { [weak storage = reader.storage] in
                guard storage?.calls.last?.account == .azureAPI else { return }
                readingAzure.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            }
            let pending = OSAllocatedUnfairLock(initialState: true)
            let load = AgentOnboardingGate.$testSetupPending.withValue({ pending.withLock { $0 } }) {
                Task {
                    XCTAssertTrue(AgentOnboardingGate.isSetupPending)
                    await model.loadStoredDataIfNeeded()
                    XCTAssertFalse(AgentOnboardingGate.isSetupPending)
                }
            }
            await fulfillment(of: [readingAzure], timeout: 2)
            XCTAssertTrue(reader.reads().contains(.openAIAPI))
            try await writer.keyManager.saveAPIKey("replacement", for: .openAI)
            pending.withLock { $0 = false }
            release.signal()
            await load.value

            XCTAssertEqual(reader.storage.value(for: .openAIAPI), "replacement")
            XCTAssertEqual(model.openAIApiKey, "old")
            XCTAssertEqual(model.customProviderApiKey, "custom")
            XCTAssertEqual(model.azureApiKey, "azure-key")
            XCTAssertNil(model.openAIModelsTask)
            XCTAssertNil(model.customModelsTask)
            XCTAssertNil(model.azureModelsTask)
        }

        func testPendingSetupDefersRestoredOpenCodeCatalogSubscription() async throws {
            let key = AgentModeViewModel.lastUsedAgentKey
            preserveDefaults([key])
            UserDefaults.standard.set(AgentProviderKind.openCode.rawValue, forKey: key)
            let setup = HeldResponse()
            let calls = Counter()
            let agent = AgentOnboardingGate.$testSetupWait.withValue({ await setup.wait() }) {
                AgentModeViewModel(
                    testWorkspacePath: "/saved",
                    codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("No session should start") },
                    testUsesProductionAgentDefaultsAndModelPolling: true,
                    testOpenCodeCatalogStream: { workspace in
                        XCTAssertEqual(workspace, "/saved")
                        calls.add()
                        return AsyncStream { $0.finish() }
                    },
                    testOpenCodeModelParameterStreamProvider: { _, _ in AsyncStream { $0.finish() } }
                )
            }
            defer { agent.stopOpenCodeModelsSubscription() }
            XCTAssertEqual(agent.selectedAgent, .openCode)
            let subscription = try XCTUnwrap(agent.openCodeModelsSubscriptionTask)
            await fulfillment(of: [setup.started], timeout: 2)
            XCTAssertEqual(calls.value, 0)
            setup.answer.finish()
            await subscription.value
            XCTAssertEqual(calls.value, 1)
        }
    #endif

    func testCancelledOrSupersededOpenAIDiscoveryPreservesCurrentModels() async throws {
        preserveDefaults(["customBaseURLOpenAI"])
        UserDefaults.standard.set("https://saved.invalid", forKey: "customBaseURLOpenAI")
        for cancel in [false, true] {
            let client = HeldResponse()
            let reader = try makeSettings(values: [.openAIAPI: "saved"], endpointModelClient: client).model
            let writer = try makeSettings(keyManager: reader.keyManager).model
            await reader.loadAllKeys()
            let lookup = try XCTUnwrap(reader.openAIModelsTask)
            await fulfillment(of: [client.started], timeout: 2)
            reader.availableOpenAIModels = ["current"]
            if cancel {
                lookup.cancel()
            } else {
                try await writer.keyManager.saveAPIKey("replacement", for: .openAI)
            }
            client.answer.finish()
            await lookup.value
            XCTAssertEqual(reader.openAIApiKey, "saved")
            XCTAssertEqual(reader.availableOpenAIModels, ["current"])
        }
    }

    func testReplacingCustomKeyDiscardsInFlightDiscoveryInAnotherWindow() async throws {
        let client = HeldResponse()
        let settings = try makeSettings(on: [.customEndpoint], values: [.customProviderAPI: "old"], endpointModelClient: client)
        let model = settings.model
        let config = try CustomProviderConfiguration(url: "https://old.invalid", defaultModel: "old", headers: [:], name: "Custom")
        try CustomProviderConfiguration.save(config)
        await model.loadAllKeys()
        let discovery = try XCTUnwrap(model.customModelsTask)
        await fulfillment(of: [client.started], timeout: 5)
        try await CustomProviderConfiguration.save(config, apiKey: "replacement", keyManager: model.keyManager)
        client.answer.finish()
        await discovery.value
        XCTAssertTrue(model.availableCustomModels.isEmpty)
    }

    func testSwitchingAzureOffDropsARunningDeploymentLookup() async throws {
        let configuration = try AzureOpenAIConfiguration(
            baseURL: XCTUnwrap(URL(string: "https://azure.test")), apiKey: "key", apiVersion: "2025-04-01-preview"
        )
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(configuration), encoding: .utf8))
        let client = HeldResponse()
        let settings = try makeSettings(on: [.azure], values: [.azureAPI: json], endpointModelClient: client)
        await settings.model.loadAllKeys()
        XCTAssertTrue(settings.model.isAzureKeyValid)
        let lookup = try XCTUnwrap(settings.model.azureModelsTask)
        await fulfillment(of: [client.started], timeout: 5)

        settings.store.setFeatures([.azure: false])
        settings.model.applyProviderSwitches()
        XCTAssertTrue(lookup.isCancelled)
        client.answer.finish()
        await lookup.value
        XCTAssertEqual(settings.model.availableAzureModels, AzureOpenAIProvider.defaultModelDescriptors)
    }

    func testSwitchingOffKeepsConnectedFlags() throws {
        let flags = ["OpenCodeCLIConnected", "CursorCLIConnected", "GrokBuildCLIConnected", "ClaudeCodeConnected", "CodexCLIConnected"]
        preserveDefaults(flags)
        for flag in flags {
            UserDefaults.standard.set(true, forKey: flag)
        }
        // Stored keys are never loaded here, so no subscription starts while the providers are on.
        let settings = try makeSettings(on: [.openCode, .cursor, .grokBuild, .claudeCode, .codex])
        let whileOn = settings.model.agentModeAvailabilityContext
        XCTAssertTrue(whileOn.openCodeAvailable && whileOn.cursorAvailable && whileOn.grokBuildAvailable)

        XCTAssertTrue(whileOn.codexAvailable && whileOn.claudeCodeAvailable)
        settings.store.setFeatures([.openCode: false, .cursor: false, .grokBuild: false, .codex: false, .claudeCode: false])
        settings.model.applyProviderSwitches()
        let whileOff = settings.model.agentModeAvailabilityContext
        XCTAssertFalse(whileOff.codexAvailable || whileOff.claudeCodeAvailable)
        XCTAssertTrue(settings.model.isCodexConnected && settings.model.isClaudeCodeConnected)
        XCTAssertFalse(whileOff.openCodeAvailable || whileOff.cursorAvailable || whileOff.grokBuildAvailable)
        XCTAssertTrue(settings.model.directConnectedCLIProviders.isDisjoint(with: [.openCode, .cursor, .grokBuild]))
        XCTAssertTrue(settings.model.isOpenCodeConnected && settings.model.isCursorConnected && settings.model.isGrokBuildConnected)
        for flag in flags {
            XCTAssertTrue(UserDefaults.standard.bool(forKey: flag), flag)
        }
    }

    func testExplicitTurnOnKeepsTheKeyBeingReplaced() async throws {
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

    func testEditingACompatibleBackendPreservesTheFamilyOptOut() throws {
        preserveDefaults([ClaudeCodeCompatibleBackendStore.configsDefaultsKey])
        let settings = try makeSettings()
        var backend = ClaudeCodeCompatibleBackendID.custom.defaultPreset
        backend.isEnabled = false
        settings.model.saveCompatibleBackendConfig(backend)
        XCTAssertEqual(settings.store.storedFeatureChoice(.customClaudeCompatible), false)

        backend.isEnabled = true
        settings.model.saveCompatibleBackendConfig(backend)
        XCTAssertEqual(settings.store.storedFeatureChoice(.customClaudeCompatible), false)
        XCTAssertTrue(settings.model.compatibleBackendConfig(for: .custom).isEnabled)

        backend.displayName = "Renamed"
        settings.model.saveCompatibleBackendConfig(backend)
        XCTAssertEqual(settings.store.storedFeatureChoice(.customClaudeCompatible), false)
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
        XCTAssertEqual(
            AgentOnboardingWizardViewModel.installedProviders(environment: ["PATH": directory.path], additionalPaths: [], candidates: [.cursor]),
            [.cursor]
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

    func testDevinNeedsAnExplicitConnectionAndRollsBackWhenMissing() async throws {
        turn(.devin, on: false) // Keep the shared discovery worker stopped.
        let checks = Counter()
        let settings = try makeSettings(devinInstalled: {
            checks.add()
            return false
        })
        XCTAssertEqual(checks.value, 0)
        do {
            try await settings.model.connectDevin()
            XCTFail("A missing installation cannot connect")
        } catch AIProviderError.invalidConfiguration {}
        XCTAssertGreaterThan(checks.value, 0)
        XCTAssertFalse(settings.model.isOn(.devin))
    }

    func testDevinConnectAfterInstallStartsOneModelRefresh() async throws {
        // The fixture owns its switch. Keep the process-wide gate closed so no CLI can start.
        turn(.devin, on: false)
        for wasEnabled in [true, false] {
            var installed = false
            let settings = try makeSettings(on: wasEnabled ? [.devin] : [], devinInstalled: { installed })
            let model = settings.model
            XCTAssertFalse(model.isDevinRuntimeInstalled)
            if wasEnabled { model.setDevinModelDiscoveryMessage("Devin CLI is not installed.") }
            let started = expectation(description: "Model refresh after Connect, previously enabled: \(wasEnabled)")
            started.assertForOverFulfill = true
            let subscription = model.$isDiscoveringDevinModels.sink { if $0 { started.fulfill() } }
            defer { subscription.cancel() }

            installed = true
            try await model.connectDevin()
            await fulfillment(of: [started], timeout: 5)
            await model.devinModelsTask?.value
            XCTAssertTrue(model.directConnectedCLIProviders.contains(.devin))
            XCTAssertNil(model.devinModelDiscoveryMessage)
        }
    }

    func testSharedKeyDoesNotEnableCompatibleBackendsOrDirectAPIs() async throws {
        let settings = try makeSettings()
        try await settings.model.saveCompatibleBackendSecret("fixture", for: .glmZAI)
        XCTAssertFalse(settings.model.isOn(.glmZAI))
        XCTAssertFalse(settings.model.isOn(.otherHTTP))
        XCTAssertFalse(settings.model.canTestCompatibleBackend(.glmZAI))
        XCTAssertTrue(settings.model.hasStoredZAIKey)
    }

    private struct CursorProbe: CursorACPModelDiscoveryClient {
        let check: @Sendable () async throws -> Void

        func service() -> CursorACPModelPollingService {
            CursorACPModelPollingService(
                client: self,
                registry: .init(update: { _ in false }, snapshot: { nil }, snapshotAfterWarm: { nil }),
                isSuspended: true
            )
        }

        func discoverModels(workspacePath _: String?) async throws -> ACPDiscoveredSessionModels? {
            try await check()
            return nil // Cursor's successful Auto fallback.
        }
    }

    func testCursorReconnectRestoresOffOnFailureAndKeepsSavedConnection() async throws {
        preserveDefaults(["CursorCLIConnected"])
        UserDefaults.standard.set(true, forKey: "CursorCLIConnected")
        let service = CursorProbe { throw URLError(.notConnectedToInternet) }.service()
        let settings = try makeSettings(cursor: service)
        let model = settings.model
        XCTAssertTrue(model.isCursorConnected)
        XCTAssertFalse(model.directConnectedCLIProviders.contains(.cursor))
        do {
            _ = try await model.testCursorConnection()
            XCTFail("The fake connection should fail")
        } catch is URLError {}
        XCTAssertFalse(model.isOn(.cursor))
        XCTAssertTrue(model.isCursorConnected)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "CursorCLIConnected"))
        XCTAssertNil(model.cursorModelsTask)
        await service.shutdown()
    }

    func testCursorConnectThenDisconnectClosesTheProviderGate() async throws {
        preserveDefaults(["CursorCLIConnected"])
        UserDefaults.standard.set(false, forKey: "CursorCLIConnected")
        let service = CursorProbe {}.service()
        let settings = try makeSettings(cursor: service)
        let model = settings.model
        let connected = try await model.testCursorConnection()
        XCTAssertTrue(connected)
        XCTAssertTrue(model.isOn(.cursor))
        XCTAssertTrue(model.isCursorConnected)
        model.disconnectCursor()
        XCTAssertFalse(model.isOn(.cursor))
        XCTAssertFalse(model.isCursorConnected)
        XCTAssertNil(model.cursorModelsTask)
        await service.shutdown()
    }

    func testCancelledCLIConnectionRespectsTheLatestChoice() async throws {
        preserveDefaults(["OpenCodeCLIConnected"])
        UserDefaults.standard.set(false, forKey: "OpenCodeCLIConnected")
        let settings = try makeSettings()
        for reenabled in [false, true] {
            do {
                try await settings.model.checkCLIConnection(.openCode) {
                    XCTAssertTrue(settings.model.isOn(.openCode))
                    if reenabled {
                        settings.store.setFeatures([.openCode: false])
                        settings.store.setFeatures([.openCode: true])
                    }
                    throw CancellationError()
                }
                XCTFail("Cancellation must reach the caller")
            } catch is CancellationError {}
            XCTAssertEqual(settings.model.isOn(.openCode), reenabled)
        }
    }

    // MARK: - Fixtures

    /// Hold a provider reply across a switch or input change without a real request.
    private final class HeldResponse: RepoPromptFoundation.HTTPClient, @unchecked Sendable {
        let started = XCTestExpectation(description: "lookup starts")
        let answer: AsyncStream<Void>.Continuation
        private let answered: AsyncStream<Void>

        private let inspect: @Sendable (URLRequest) -> Void

        init(inspect: @escaping @Sendable (URLRequest) -> Void = { _ in }) {
            self.inspect = inspect
            (answered, answer) = AsyncStream<Void>.makeStream()
        }

        func wait() async {
            started.fulfill()
            for await _ in answered {}
        }

        func data(for request: URLRequest) async throws -> RepoPromptFoundation.HTTPResponse {
            inspect(request)
            await wait()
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
        let settings = try makeSettings(values: [.openAIAPI: "fixture-value"])
        let pool = DisposableProviderPool(keyManager: settings.model.keyManager)
        /// `nil` if the provider no longer keeps its key under this name.
        func key(of provider: AIProvider) -> String? {
            Mirror(reflecting: provider).children.first { $0.label == "cachedApiKey" }?.value as? String
        }

        let before = try await pool.createProvider(for: .gpt6Luna)
        XCTAssertEqual(key(of: before), "fixture-value")
        try await settings.model.keyManager.deleteAPIKey(for: .openAI)
        let after = try await pool.createProvider(for: .gpt6Luna)
        XCTAssertEqual(key(of: after), "")
    }

    /// The next chat would send the new key to the address that is saved, not to the tested one.
    func testNewOpenAIKeyIsNotSavedBeforeItsAddress() async throws {
        preserveDefaults(["customBaseURLOpenAI", "customOpenAIVersionOverride"])
        UserDefaults.standard.set("https://saved.invalid", forKey: "customBaseURLOpenAI")
        UserDefaults.standard.set("v1", forKey: "customOpenAIVersionOverride")
        var queries: StubbedQueries?
        let settings = try makeSettings(values: [.openAIAPI: "old-value"], queries: {
            let stub = StubbedQueries(keyManager: $0)
            queries = stub
            return stub
        })
        settings.model.openAIApiKey = "new-value"

        for typed in ["https://typed.invalid", "https://saved.invalid/v2", ""] {
            settings.model.openAIBaseURL = typed
            do {
                _ = try await settings.model.validateOpenAIKey()
                XCTFail("\(typed) is not the saved address")
            } catch AIProviderError.invalidConfiguration {}
        }

        // Without a saved version, chats use v1.
        UserDefaults.standard.removeObject(forKey: "customOpenAIVersionOverride")
        settings.model.openAIBaseURL = "https://saved.invalid/v1"
        let isValid = try await settings.model.validateOpenAIKey()
        XCTAssertFalse(isValid, "The address is accepted and the stub's test fails")

        try XCTUnwrap(queries).testResult = {
            UserDefaults.standard.set("https://other-window.invalid", forKey: "customBaseURLOpenAI")
            return true
        }
        do {
            _ = try await settings.model.validateOpenAIKey()
            XCTFail("The saved address changed during the test")
        } catch AIProviderError.invalidConfiguration {}
        XCTAssertEqual(settings.storage.value(for: .openAIAPI), "old-value")
    }

    func testAKeyChangeEndsTheUseOfTheGrokProcessStartedBeforeIt() async throws {
        turn(.grokBuild, on: true)
        let keys = SecureKeysService(secureStorage: TestSecureStorageBackend())
        func launchedProvider() async throws -> any ACPAgentProvider {
            let provider = try await ACPAgentProviderFactory.makeProvider(for: .grokBuild, modelString: nil) { "fixture-value" }
            return try XCTUnwrap(provider)
        }

        let first = try await launchedProvider()
        XCTAssertTrue(first.launchKeyIsCurrent)
        try keys.saveAPIKey("changed-value", for: .grokAPI)
        XCTAssertFalse(first.launchKeyIsCurrent)

        let second = try await launchedProvider()
        XCTAssertTrue(second.launchKeyIsCurrent)
        try keys.deleteAPIKey(for: .grokAPI)
        XCTAssertFalse(second.launchKeyIsCurrent)
    }

    func testTurningOffDisconnectedClaudeDuringKimiTestPreservesPreviousResult() async throws {
        preserveDefaults([ClaudeCodeCompatibleBackendStore.configsDefaultsKey])
        let held = HeldResponse()
        let checks = Counter()
        let probe = ClaudeAccountProbe(binaryOperation: {
            checks.add()
            if checks.value == 1 { await held.wait() }
            return .binaryMissing(message: "CLI missing")
        })
        let settings = try makeSettings(on: [.claudeCode, .kimiCode], claudeAccountProbe: probe)
        let model = settings.model
        model.isClaudeCodeConnected = false
        model.compatibleBackendStore.saveConfig(ClaudeCodeCompatibleBackendID.kimi.defaultPreset)
        model.compatibleBackendSecretPresence[.kimi] = true
        let previous = ClaudeCompatibleBackendTestResult.success(responseTimeMilliseconds: 42)
        model.setCompatibleBackendLastTestResult(previous, for: .kimi)

        func testKimi() async -> ClaudeCompatibleBackendTestResult {
            await model.testCompatibleBackendConnection(.kimi, binaryStatus: { await model.refreshClaudeCodeBinaryStatus() }) { _ in
                XCTFail("No backend request should start without a confirmed binary")
                return false
            }
        }
        let pending = Task { await testKimi() }
        await fulfillment(of: [held.started], timeout: 2)
        settings.store.setFeatures([.claudeCode: false])
        held.answer.finish()
        let cancelled = await pending.value
        XCTAssertEqual(cancelled, .failed(message: CancellationError().localizedDescription))
        XCTAssertTrue(model.canTestCompatibleBackend(.kimi))
        XCTAssertEqual(model.compatibleBackendLastTestResult[.kimi], previous)

        // A subsequent completed check must still report a genuinely missing executable.
        let missing = await testKimi()
        XCTAssertEqual(missing, .binaryMissing(message: "CLI missing"))
        XCTAssertEqual(model.compatibleBackendLastTestResult[.kimi], missing)
        XCTAssertEqual(checks.value, 2)
    }

    func testUnrelatedSwitchDoesNotDiscardKimiSecretRead() async throws {
        let settings = try makeSettings(on: [.kimiCode])
        let held = HeldResponse()
        let read = Task {
            await settings.model.loadCompatibleBackendState { id in
                XCTAssertEqual(id, .kimi)
                await held.wait()
                return true
            }
        }
        await fulfillment(of: [held.started], timeout: 2)
        settings.store.setFeatures([.spotlight: false])
        held.answer.finish()
        await read.value
        XCTAssertTrue(settings.model.compatibleBackendHasSecret(.kimi))
    }

    func testDisconnectReachesSecondWindowWhileOff() async throws {
        let keys = ["OpenCodeCLIConnected", "CursorCLIConnected", "GrokBuildCLIConnected"]
        preserveDefaults(keys)
        for key in keys {
            UserDefaults.standard.set(true, forKey: key)
        }
        let a = try makeSettings(on: [.openCode, .cursor, .grokBuild])
        let b = APISettingsViewModel(
            aiQueriesService: a.model.aiQueriesService, keyManager: a.model.keyManager, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false }, antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }, featureSettings: a.store
        )
        defer { b.prepareForWindowClose() }
        XCTAssertTrue(b.isOpenCodeConnected && b.isCursorConnected && b.isGrokBuildConnected)
        await expect(b.$isOpenCodeConnected, toBecome: false) { a.model.disconnectOpenCode() }
        await expect(b.$isCursorConnected, toBecome: false) { a.model.disconnectCursor() }
        await expect(b.$isGrokBuildConnected, toBecome: false) { a.model.disconnectGrokBuild() }
        a.store.setFeatures([.openCode: true, .cursor: true, .grokBuild: true])
        b.applyProviderSwitches()
        XCTAssertFalse(b.isOpenCodeConnected || b.isCursorConnected || b.isGrokBuildConnected)
        XCTAssertTrue(b.directConnectedCLIProviders.isDisjoint(with: [.openCode, .cursor, .grokBuild]))
    }

    func testDirectClaudeAndKimiUseIndependentPickerAndFactoryGates() async throws {
        let store = ClaudeCodeCompatibleBackendStore.shared
        preserveDefaults([ClaudeCodeCompatibleBackendStore.configsDefaultsKey, store.configuredDefaultsKey(for: .kimi)])
        store.saveConfig(ClaudeCodeCompatibleBackendID.kimi.defaultPreset)
        store.setConfigured(true, for: .kimi)
        let kimi = try XCTUnwrap(ClaudeCodeAIModelCatalog.compatibleBackendModelsForPicker(.kimi).first)
        let settings = try makeSettings(on: [.kimiCode])
        let model = settings.model
        model.isClaudeCodeConnected = true
        model.compatibleBackendConfigs[.kimi] = ClaudeCodeCompatibleBackendID.kimi.defaultPreset
        model.compatibleBackendSecretPresence[.kimi] = true
        for direct in [false, true] {
            let choices: [OptionalFeature: Bool] = [.claudeCode: direct, .kimiCode: !direct]
            settings.store.setFeatures(choices)
            GlobalSettingsStore.shared.setFeatures(choices)
            let enabled: AIModel = direct ? .claudeCode : kimi
            let disabled: AIModel = direct ? kimi : .claudeCode
            XCTAssertTrue(model.oracleModelIsAvailable(enabled))
            XCTAssertFalse(model.oracleModelIsAvailable(disabled))
            let provider = try await AIProviderFactory.createProvider(for: .claudeCode, key: "", model: enabled.rawValue)
            XCTAssertTrue(provider is ClaudeCodeProvider)
            await assertDisabled(direct ? .kimiCode : .claudeCode) {
                _ = try await AIProviderFactory.createProvider(for: .claudeCode, key: "", model: disabled.rawValue)
            }
        }
    }

    func testChangedKeyReachesTheOtherWindows() async throws {
        preserveDefaults(["customBaseURLOpenAI"])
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

        // With a custom address only the deletion counts: the new key may belong to another address.
        UserDefaults.standard.set("https://other.example", forKey: "customBaseURLOpenAI")
        other.model.openAIApiKey = "old-value"
        await expect(other.model.$openRouterApiKey, toBecome: "later-value") {
            Task {
                try await keys.saveAPIKey("new-value", for: .openAI)
                try await keys.saveAPIKey("later-value", for: .openRouter)
            }
        }
        XCTAssertEqual(other.model.openAIApiKey, "old-value")
        await expect(other.model.$openAIApiKey, toBecome: "") {
            Task { try await keys.deleteAPIKey(for: .openAI) }
        }
    }

    /// Every provider is switched off unless it is listed.
    private func makeSettings(
        on: Set<OptionalFeature> = [],
        values: [SecureStorageAccount: String] = [:],
        keyManager: KeyManager? = nil,
        endpointModelClient: HeldResponse? = nil,
        storedDataLoadBoundary: (@MainActor @Sendable () async -> Void)? = nil,
        queries: (KeyManager) -> AIQueriesService = { AIQueriesService(keyManager: $0) },
        cursor: CursorACPModelPollingService = .shared,
        claudeAccountProbe: ClaudeAccountProbe = ClaudeAccountProbe(),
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
            aiQueriesService: queries(keys),
            keyManager: keys,
            loadStoredDataOnInit: false,
            claudeAccountProbe: claudeAccountProbe,
            cursorModelPollingService: cursor,
            storedDataLoadBoundary: storedDataLoadBoundary,
            antigravityRuntimeInstalledProvider: { false },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: devinInstalled,
            featureSettings: store,
            endpointModelClient: endpointModelClient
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

@MainActor
final class ProviderRowTests: XCTestCase {
    func testBrowserActionPreservesLoginInterlocksAndDeviceCodeRecovery() {
        var starts = 0
        func login(signedIn: Bool = false, unavailable: Bool = false, loading: Bool = false, flow: CodexManagedLoginFlow? = nil, allowed: Bool = true) -> ProviderAction? {
            ProviderAction.codexSignIn(signedIn: signedIn, unavailable: unavailable, loading: loading, flow: flow, canAttempt: allowed) { starts += 1 }
        }
        XCTAssertNil(login(signedIn: true))
        XCTAssertNil(login(unavailable: true))
        login(loading: true)?.run?()
        login(flow: .browser)?.run?()
        login(allowed: false)?.run?()
        XCTAssertEqual(starts, 0)
        login()?.run?()
        XCTAssertEqual(starts, 1)
        login(flow: .deviceCode, allowed: false)?.run?()
        XCTAssertEqual(starts, 2)
    }

    func testDiscoveryDoesNotRunOnReadOrDuplicateARefresh() {
        var calls = 0
        func row(enabled: Bool = true, verified: Bool = false, checking: Bool = false, discovering: Bool = false, error: String? = nil) -> ProviderDiscovery {
            ProviderDiscovery(enabled: enabled, verified: verified, checking: checking, discovering: discovering, error: error) { calls += 1 }
        }
        let disabled = row(enabled: false, verified: true)
        XCTAssertEqual(disabled.status, "Off")
        XCTAssertNil(disabled.primary)
        XCTAssertNil(row(enabled: false, checking: true, error: "Stale").primary)
        XCTAssertEqual(row().status, "Not checked")
        XCTAssertEqual(row(verified: true, error: "Failure").status, "Check failed")
        XCTAssertNil(row(verified: true).primary)
        row(checking: true).primary?.run?()
        row(discovering: true).primary?.run?()
        XCTAssertEqual(calls, 0)
        row().primary?.run?()
        XCTAssertEqual(calls, 1)
    }

    func testCachedConnectionCannotMaskMissingExecutableOrFailedCheck() {
        XCTAssertEqual(ProviderStatus.codex(.idle, verified: false), "Not checked")
        XCTAssertEqual(ProviderStatus.codex(.executableUnavailable(message: "Missing"), verified: true), "Runtime unavailable")
        XCTAssertEqual(ProviderStatus.claude(.binaryMissing(message: "Missing"), verified: true, error: "Failure", testing: false), "CLI not found")
        XCTAssertEqual(ProviderStatus.claude(.binaryPresent, verified: true, error: "Failure", testing: false), "Check failed")
    }

    func testBackendTestResultIsNotActivationAuthority() {
        func status(active: Bool, passed: Bool?, cli: ClaudeCodeCLIStatus = .binaryPresent, secret: Bool? = true) -> String {
            ProviderStatus.backend(ClaudeCodeCompatibleBackendID.kimi.defaultPreset, cli: cli, hasSecret: secret, active: active, testing: false, passed: passed)
        }
        XCTAssertEqual(status(active: false, passed: true), "Test passed · Not active")
        XCTAssertEqual(status(active: true, passed: nil), "Active")
        XCTAssertEqual(status(active: true, passed: false), "Active · Test failed")
        XCTAssertEqual(status(active: true, passed: true, cli: .binaryMissing(message: "Missing")), "Claude CLI not found")
        XCTAssertEqual(status(active: false, passed: true, secret: nil), "Not checked")
        XCTAssertEqual(status(active: false, passed: true, secret: false), "Needs API key")
    }

    func testGroupedKeySearchTargetsTheRightEditor() {
        XCTAssertEqual(APISettingsView.KeySection.otherProvider("Claude Code GLM"), .zAI)
        XCTAssertEqual(APISettingsView.KeySection.otherProvider("Groq"), .groq)
        XCTAssertEqual(APISettingsView.KeySection.otherProvider("xAI"), .grok)
        XCTAssertNil(APISettingsView.KeySection.otherProvider("Other API providers"))
    }

    func testAllConnectorsOffOffersProvidersInsteadOfSignIn() throws {
        let store = GlobalSettingsStore.shared
        let connectors = OptionalFeature.allCases.filter(\.isAgentConnector)
        let saved = store.optionalFeatures()
        defer { store.setFeatures(Dictionary(uniqueKeysWithValues: connectors.map { ($0, saved.isOn($0)) })) }
        store.setFeatures(Dictionary(uniqueKeysWithValues: connectors.map { ($0, false) }))
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false }, antigravityCLIInstalledProvider: { false }, devinRuntimeInstalledProvider: { false }
        )
        defer { settings.prepareForWindowClose() }
        var destination: SettingsTab?
        let setup = AgentSetupView(apiSettingsVM: settings, openProject: { XCTFail("Unexpected project") }) { destination = $0 }
        _ = try capture(setup.frame(height: 650), name: "setup-all-off", width: 744) { elements in
            let names = elements.map(self.accessibleName)
            XCTAssertFalse(names.contains("Sign In with ChatGPT"))
            let button = try XCTUnwrap(elements.first { self.accessibleName($0) == "Open Providers…" })
            XCTAssertTrue(self.press(button))
        }
        XCTAssertEqual(destination, .cliProviders)
    }

    func testExpandedOffRowDoesNotConstructSetupOrExposeStaleConnection() throws {
        var builds = 0
        func setup() -> Text {
            builds += 1
            return Text("Synthetic setup")
        }
        func row(on: Bool) -> some View {
            ProviderRow(
                title: "Codex", status: "Connected", primary: ProviderAction("Sign In") { XCTFail("Unexpected login") },
                cli: CLIProviderControls(enabled: .constant(on), saved: true), expanded: .constant(true), detail: setup
            )
        }
        _ = try capture(row(on: false), name: "codex-suspended", width: 340) { elements in
            let names = elements.map(self.accessibleName)
            XCTAssertTrue(names.contains("Codex details, Off · Configuration saved"))
            XCTAssertFalse(names.contains("Sign In, Codex"))
            XCTAssertTrue(elements.contains { self.accessibleName($0) == "Turn on to set up." || self.axValue($0) as? String == "Turn on to set up." })
        }
        XCTAssertEqual(builds, 0)
        _ = try capture(row(on: true), name: "codex-enabled", width: 340)
        XCTAssertGreaterThan(builds, 0)
    }

    func testConnectorAndDisclosureHaveIndependentAccessibleActions() throws {
        var enabled = false
        var expanded = false
        let row = ProviderRow(
            title: "Kimi Code", status: "Not checked",
            cli: CLIProviderControls(enabled: Binding(get: { enabled }, set: { enabled = $0 }), error: "Could not save. Try again."),
            expanded: Binding(get: { expanded }, set: { expanded = $0 })
        ) {}
        _ = try capture(row, name: "kimi-save-error", width: 340) { elements in
            let details = try XCTUnwrap(elements.first { self.accessibleName($0) == "Kimi Code details, Off" })
            let toggle = try XCTUnwrap(elements.first { self.accessibleName($0) == "Kimi Code connector" })
            XCTAssertEqual(self.axValue(details) as? String, "Collapsed")
            XCTAssertNotNil(self.axValue(toggle))
            XCTAssertTrue(self.press(details))
            XCTAssertTrue(expanded)
            XCTAssertFalse(enabled)
            XCTAssertTrue(self.press(toggle))
            XCTAssertTrue(enabled)
            XCTAssertTrue(expanded)
        }
    }

    func testCustomNeedsExplicitPermissionDespiteSavedKeyAndPastSuccess() throws {
        var config = ClaudeCodeCompatibleBackendID.custom.defaultPreset
        config.baseURL = "https://example.invalid/anthropic"
        let status = ProviderStatus.backend(config, cli: .binaryPresent, hasSecret: true, active: true, testing: false, passed: true)
        XCTAssertEqual(status, "Setup needed")
        var decisions: [Bool] = []
        config.isEnabled = true
        let permission = CustomEndpointPermission(config: config) { decisions.append($0) }
        _ = try capture(permission, name: "custom-revoke", width: 340) { elements in
            XCTAssertTrue(decisions.isEmpty)
            let revoke = try XCTUnwrap(elements.first { self.accessibleName($0) == "Revoke endpoint permission" })
            XCTAssertTrue(self.press(revoke))
        }
        XCTAssertEqual(decisions, [false])
    }

    /// SwiftUI nodes support AppKit's attribute and action selectors, but do not
    /// formally conform to NSAccessibilityProtocol. Do not drop them during traversal.
    private func accessibleName(_ element: AnyObject) -> String {
        if let label = element.accessibilityLabel?(), !label.isEmpty { return label }
        return element.accessibilityTitle?() ?? ""
    }

    private func axValue(_ element: AnyObject) -> Any? {
        let getter: (() -> Any?)? = element.accessibilityValue
        return getter?()
    }

    private func press(_ element: AnyObject) -> Bool {
        element.accessibilityPerformPress?() == true
    }

    private func descendants(_ parent: AnyObject) -> [AnyObject] {
        let children = parent.accessibilityChildren?() ?? []
        return children.map { $0 as AnyObject }.flatMap { [$0] + descendants($0) }
    }

    private final class PreviewWindow: NSWindow {
        override var isKeyWindow: Bool {
            true
        }

        override var isMainWindow: Bool {
            true
        }
    }

    private func capture(
        _ rows: some View, name: String, width: CGFloat, scheme: ColorScheme = .dark,
        inspect: (([AnyObject]) throws -> Void)? = nil
    ) throws -> Data {
        // Local reviewers can pre-create this ignored directory to retain synthetic renders
        // after the test runner removes its temporary home.
        let previews = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/provider-previews", isDirectory: true)
        let directory = FileManager.default.fileExists(atPath: previews.path)
            ? previews : FileManager.default.temporaryDirectory.appendingPathComponent("provider-previews", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Request the test process's in-memory accessibility hierarchy only.
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let root = rows.frame(width: width).fixedSize(horizontal: false, vertical: true)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme)
            .environment(\.controlActiveState, .key)
            .tint(.blue)
        let controller = NSHostingController(rootView: root)
        let host = controller.view
        let window = PreviewWindow(contentViewController: controller)
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.colorSpace = .sRGB
        window.setContentSize(host.fittingSize)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.displayIfNeeded()
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: NSPoint(x: 16, y: 16)))
        let deadline = Date(timeIntervalSinceNow: 1)
        while inspect != nil, host.accessibilityChildren()?.isEmpty != false, Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: deadline)
        }
        host.layoutSubtreeIfNeeded()
        host.display()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent(name + ".png"))
        try inspect?(descendants(host))
        return png
    }

    func testEnabledGrokBuildNoticePreview() throws {
        let row = ProviderRowsFixture(enabled: true, longName: false).grokRow(verified: false)
        XCTAssertEqual(row.notice, ProviderNotice.grokCLI)
        XCTAssertEqual(row.primary?.title, "Check Connection")
        XCTAssertNotNil(row.primary?.run)
        _ = try capture(row.padding(16), name: "grok-build-enabled-unverified", width: 744)
    }

    func testProviderConnectionPreviews() throws {
        // Default 960 pt window less 215 pt sidebar and divider.
        for width in [CGFloat(744), CGFloat(340)] {
            let size = width == 744 ? "native" : "narrow"
            let off = ProviderRowsFixture(enabled: false, longName: false)
            let on = ProviderRowsFixture(enabled: true, longName: width == 340)
            for scheme in [ColorScheme.light, .dark] {
                let disabled = try capture(off.apps, name: "\(size)-off-\(scheme)", width: width, scheme: scheme) { elements in
                    XCTAssertEqual(elements.count(where: { self.accessibleName($0).hasSuffix(" connector") }), 10)
                }
                let enabled = try capture(on.apps, name: "\(size)-mixed-\(scheme)", width: width, scheme: scheme) { elements in
                    let names = elements.map(self.accessibleName)
                    XCTAssertEqual(names.count(where: { $0.hasSuffix(" connector") }), 10)
                    let text = names + elements.compactMap { self.axValue($0) as? String }
                    XCTAssertEqual(text.count(where: { $0 == ProviderNotice.runs }), 1)
                    XCTAssertTrue(text.contains(ProviderNotice.endpoint))
                    XCTAssertTrue(text.contains(ProviderNotice.test))
                    XCTAssertTrue(names.contains("Allow this endpoint…"))
                    XCTAssertTrue(names.contains("Kimi Code details, Off · Configuration saved"))
                    XCTAssertTrue(names.contains("Z.ai details, Active"))
                    XCTAssertTrue(names.contains { $0.hasPrefix("Custom") && $0.hasSuffix("details, Setup needed") })
                    XCTAssertFalse(names.contains("Manage") || names.contains("Turn Off"))
                }
                XCTAssertNotEqual(disabled, enabled)
            }
            let apiOff = try capture(off.api, name: "api-\(size)-off", width: width)
            let apiOn = try capture(on.api, name: "api-\(size)-on", width: width)
            XCTAssertNotEqual(apiOff, apiOn)
        }
    }
}

@MainActor
private struct ProviderRowsFixture {
    let enabled: Bool
    let longName: Bool

    func grokRow(verified: Bool) -> ProviderRow<EmptyView> {
        let grok = ProviderDiscovery(enabled: enabled, verified: verified, checking: false, discovering: false, error: nil) {}
        return ProviderRow(
            title: "Grok Build", status: grok.status, notice: ProviderNotice.grokCLI, primary: grok.primary,
            cli: CLIProviderControls(enabled: .constant(enabled)), expanded: .constant(false)
        ) {}
    }

    private func row(_ title: String, _ status: String, on: Bool, saved: Bool = false, notice: String? = nil) -> some View {
        ProviderRow(
            title: title, status: status, notice: notice,
            cli: CLIProviderControls(enabled: .constant(on), saved: saved), expanded: .constant(false)
        ) {}
    }

    var apps: some View {
        var config = ClaudeCodeCompatibleBackendID.custom.defaultPreset
        config.baseURL = "https://example.invalid/anthropic"
        return VStack(alignment: .leading) {
            Text("Agent CLIs").font(.title2.bold())
            Text(ProviderNotice.runs)
            row("Codex", "Connected", on: false, saved: true)
            Divider()
            row("Claude Code", "Sign-in required", on: enabled)
            Divider()
            Text(ProviderNotice.compatible)
            row("Z.ai", "Active", on: enabled)
            Divider()
            row("Kimi Code", "Connected", on: false, saved: true)
            Divider()
            ProviderRow(
                title: longName ? "Custom · SyntheticDevelopmentEndpointWithAnUnusuallyLongUnbrokenDisplayName" : "Custom",
                status: ProviderStatus.backend(config, cli: .binaryPresent, hasSecret: true, active: false, testing: false, passed: nil),
                notice: ProviderNotice.endpoint,
                cli: CLIProviderControls(enabled: .constant(enabled), saved: true), expanded: .constant(true)
            ) {
                CustomEndpointPermission(config: config) { _ in XCTFail("Rendering must not grant consent") }
                Text(ProviderNotice.test)
            }
            Divider()
            row("OpenCode", "Connected", on: enabled)
            Divider()
            row("Cursor CLI", "Not checked", on: enabled)
            Divider()
            grokRow(verified: enabled)
            Divider()
            row("Google Antigravity", "Runtime not found", on: enabled)
            Divider()
            row("Devin", "Installed", on: enabled)
        }
        .padding(16)
    }

    var api: some View {
        VStack(alignment: .leading) {
            Text("API keys").font(.title2.bold())
            Text(APISettingsView.apiChargeNotice(for: MCPFilesystemIdentity.current.product)).foregroundStyle(.secondary)
            key("Anthropic", configured: true)
            key("OpenAI")
            key("Gemini")
            ProviderSwitch(title: "Azure OpenAI", notice: "Enabling restores saved keys and settings.", enabled: .constant(false))
            Divider()
            ProviderSwitch(title: "Other API providers", notice: ProviderNotice.otherAPI(enabled: enabled), enabled: .constant(enabled))
            if enabled {
                VStack(alignment: .leading) {
                    key("DeepSeek")
                    key("Fireworks AI")
                    key("Grok (xAI)", configured: true)
                    key("Groq")
                    key("Z.ai", configured: true)
                    ProviderRow(title: "Ollama / LM Studio", status: "Set up a model", expanded: .constant(false)) {}
                }
            }
        }
        .padding()
    }

    @ViewBuilder
    private func key(_ title: String, configured: Bool = false) -> some View {
        ProviderRow(title: title, status: configured ? "Configured" : "No key entered", disclosure: configured ? "Manage" : "Add Key", expanded: .constant(false)) {}
        Divider()
    }
}
