import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

/// What the optional features cost with a large number of windows and chats.
@MainActor
final class OptionalFeatureLaunchTests: XCTestCase {
    private let settings = GlobalSettingsStore.shared
    private var previous: [OptionalFeature: Bool] = [:]

    override func setUp() async throws {
        previous = Dictionary(uniqueKeysWithValues: OptionalFeature.allCases.map {
            ($0, settings.optionalFeatures().isOn($0))
        })
    }

    override func tearDown() async throws {
        settings.setFeatures(previous)
    }

    func testFiftyWindowsWithFourThousandChatsRunOnlyWhatIsOn() async {
        settings.setFeatures(everyFeature(false))
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let presence = manager.operatorPresenceIndex
        var starts: [OptionalFeature] = [], stops: [OptionalFeature] = [], retired: [UUID] = []
        func counted(_ feature: OptionalFeature) -> OptionalFeatureReconciler.Worker {
            .init(start: { starts.append(feature) }, stop: { stops.append(feature) })
        }
        let reconciler = OptionalFeatureReconciler(
            settings: settings, manager: manager,
            workers: [
                .mobileRemote: counted(.mobileRemote), .spotlight: counted(.spotlight),
                .operatorPresence: .init(start: {
                    starts.append(.operatorPresence)
                    presence.start(in: manager)
                }, stop: {
                    stops.append(.operatorPresence)
                    presence.stop()
                })
            ],
            retireProvider: { session, _ in retired.append(session.tabID) }
        )
        reconciler.start()

        var cursorChats: Set<UUID> = []
        let windows = (0 ..< 50).map { _ in
            let window = WindowState(windowStatesManager: manager)
            manager.registerWindowState(window)
            let scope = window.agentModeViewModel.runtimeHost.scope
            let sessions = (0 ..< 80).map { index in
                let session = scope.makeSession(tabID: UUID())
                session.selectedAgent = index == 0 ? .cursor : .claudeCode
                if index == 0 { cursorChats.insert(session.tabID) }
                return session
            }
            scope.replaceSessions(Dictionary(uniqueKeysWithValues: sessions.map { ($0.tabID, $0) }))
            return window
        }
        func assertRunning(_ isOn: Bool, line: UInt = #line) {
            XCTAssertEqual(presence.inputMonitor != nil, isOn, line: line)
            XCTAssertEqual(presence.observations.isEmpty, !isOn, line: line)
            for window in windows {
                XCTAssertEqual(
                    window.workspaceManager.test_workspaceDidSwitchListenerCount(label: "discover"), isOn ? 1 : 0, line: line
                )
            }
        }

        assertRunning(false)
        // Work that would wake an optional worker finds none.
        windows.forEach { $0.refreshOperatorPresence() }
        settings.setFeatures([.history: true])
        XCTAssertTrue(presence.records.isEmpty)
        XCTAssertTrue(starts.isEmpty)
        assertRunning(false)

        let appWide: Set<OptionalFeature> = [.mobileRemote, .spotlight, .operatorPresence]
        settings.setFeatures(everyFeature(true))
        XCTAssertEqual(starts.count, 3)
        XCTAssertEqual(Set(starts), appWide)
        XCTAssertTrue(stops.isEmpty)
        assertRunning(true)

        retired = []
        settings.setFeatures(everyFeature(false))
        XCTAssertEqual(starts.count, 3)
        XCTAssertEqual(stops.count, 3)
        XCTAssertEqual(Set(stops), appWide)
        // The runtime store is process-wide, so count only the chats made here.
        XCTAssertEqual(retired.filter(cursorChats.contains).count, 50, "Each chat of a switched-off provider is reached once")
        assertRunning(false)

        reconciler.freeze()
        manager.setTerminatingForTesting(true)
        for window in windows {
            window.beginClose()
            manager.unregisterWindowState(window)
            await window.tearDown()
        }
    }

    /// Detached chats wait for this check at launch and are refused without it.
    func testProviderSettingsBecomeReadyWithEveryFeatureOff() async {
        settings.setFeatures(everyFeature(false))
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys)
        defer { api.prepareForWindowClose() }
        let ready = await api.awaitInitialAgentProviderSettings(until: .now.advanced(by: .seconds(30)))
        XCTAssertTrue(ready)
    }

    private func everyFeature(_ isOn: Bool) -> [OptionalFeature: Bool] {
        Dictionary(uniqueKeysWithValues: OptionalFeature.allCases.map { ($0, isOn) })
    }
}
