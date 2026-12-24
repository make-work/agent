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
        for feature in OptionalFeature.allCases where feature.isProvider {
            turn(feature, on: true)
        }
        try await super.tearDown()
    }

    /// Switches a provider for the code under test, which reads the shared store. Evidence is held in
    /// memory only, so nothing is saved.
    private func turn(_ feature: OptionalFeature, on: Bool) {
        GlobalSettingsStore.shared.recordEvidence([feature: on])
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

    // MARK: - Fixtures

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
