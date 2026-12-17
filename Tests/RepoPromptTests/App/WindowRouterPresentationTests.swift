import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

@MainActor
final class WindowRouterPresentationTests: XCTestCase {
    func testRouterIsCreatedOnlyForTheWindowThatOpensSettings() async {
        let first = WindowState(windowStatesManager: .shared)
        let second = WindowState(windowStatesManager: .shared)
        defer { first.beginClose(preservingOversightIntent: false) }
        first.apiSettingsViewModel.setAvailableCodexModels([])
        XCTAssertEqual(first.routerPresentationCountForTesting, 0)
        XCTAssertEqual(second.routerPresentationCountForTesting, 0)
        let presenter = first.routerSettingsViewModel
        await presenter.refresh()
        XCTAssertTrue(first.routerSettingsViewModel === presenter)
        XCTAssertEqual(first.routerPresentationCountForTesting, 1)
        second.beginClose(preservingOversightIntent: false)
        XCTAssertEqual(second.routerPresentationCountForTesting, 0)
    }

    private func makeStore() throws -> GlobalSettingsStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let suite = "RouterSettings.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let fileStore = GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json"))
        try fileStore.save(GlobalSettingsDocument(scalarPreferences: .init(modelRouter: .init(enabled: false, selectedBackendRawValue: nil))))
        return GlobalSettingsStore(defaults: defaults, fileStore: fileStore)
    }

    func testBundledRuntimeSelectsDefaultBeforePresentation() async throws {
        let store = try makeStore()
        XCTAssertNil(store.modelRouterConfiguration().selectedBackendRawValue)
        let runtime = AgentTaskRouterRuntime(
            secureKeys: SecureKeysService(secureStorage: TestSecureStorageBackend()),
            settingsStore: store
        )
        XCTAssertEqual(store.modelRouterConfiguration().selectedBackendRawValue, DecisionServiceID.jev.rawValue)
        await runtime.teardown()
    }

    func testDeferredFactoryUsesInjectedRuntimeAndSettings() async throws {
        let store = try makeStore()
        let backend = AgentRepromptDecisionBackend()
        let runtime = try AgentTaskRouterRuntime(registrations: [.init(service: backend, configuration: nil)], demandSource: store)
        let composition = WindowStateCompositionFactory.make(
            windowID: -1918,
            sharedMCPService: WindowState.sharedMCPService,
            settingsStore: store,
            keyManager: KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false,
            modelRouterRuntime: runtime
        )
        XCTAssertNil(store.modelRouterConfiguration().selectedBackendRawValue)
        let presenter = composition.makeRouterSettingsViewModel()
        await presenter.refresh()
        XCTAssertEqual(presenter.serviceRows.map(\.displayName), [backend.displayName])
        XCTAssertEqual(store.modelRouterConfiguration().selectedBackendRawValue, backend.id.rawValue)
        composition.apiSettingsViewModel.prepareForWindowClose()
        await composition.agentModeViewModel.test_retireAndCancelFixture()
        await runtime.teardown()
    }
}
