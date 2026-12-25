import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

@MainActor
final class OptionalFeatureReconcilerTests: XCTestCase {
    private var events: [String] = []
    private var retired: [UUID] = []

    func testLaunchStartsExactlyTheWorkersThatAreOn() throws {
        let workers: [OptionalFeature] = [.mobileRemote, .spotlight, .operatorPresence]
        for on in [[], workers] {
            events = []
            let settings = try makeSettings(Dictionary(uniqueKeysWithValues: workers.map { ($0, on.contains($0)) }))
            let reconciler = makeReconciler(settings, workers: workers)
            XCTAssertEqual(events, [], "Building the owner starts nothing")
            reconciler.start()
            reconciler.start()
            settings.setFeatures([.branchSwitcher: true])
            XCTAssertEqual(events.sorted(), on.map { "start \($0)" }.sorted())
        }
    }

    func testEachSwitchStopsAndRestartsOnlyItsOwnWorker() throws {
        let settings = try makeSettings([.mobileRemote: false, .spotlight: true])
        let reconciler = makeReconciler(settings, workers: [.mobileRemote, .spotlight])
        reconciler.start()
        for isOn in [false, false, true, true, false, true] {
            settings.setFeatures([.spotlight: isOn])
        }
        XCTAssertEqual(events, [
            "start spotlight", "stop spotlight", "start spotlight", "stop spotlight", "start spotlight"
        ])
        settings.setFeatures([.mobileRemote: true, .spotlight: false])
        XCTAssertEqual(Set(events.suffix(2)), ["start mobileRemote", "stop spotlight"])
    }

    func testNothingStartsOnceQuitHasBegun() throws {
        let settings = try makeSettings([.spotlight: false])
        let reconciler = makeReconciler(settings, workers: [.spotlight])
        reconciler.start()
        reconciler.freeze()
        settings.setFeatures([.spotlight: true])
        reconciler.start()
        XCTAssertEqual(events, [])
    }

    /// Chats in windows and chats that keep running without one both hold provider processes.
    func testSwitchingAProviderOffReachesEveryChatThatUsesIt() async throws {
        let manager = makeManager()
        let window = WindowState(windowStatesManager: manager)
        manager.registerWindowState(window)
        addTeardownBlock { @MainActor in
            window.beginClose()
            manager.unregisterWindowState(window)
            await window.tearDown()
        }
        await window.agentModeViewModel.test_ensureRuntimeBootstrapped()
        let shown = await AgentSessionActor.run {
            let session = AgentTabSession(tabID: UUID())
            session.selectedAgent = .cursor
            return session
        }
        await window.agentModeViewModel.test_installLiveSession(shown)

        let scope = await makeRetainedScope()
        let sessionID = UUID()
        let (hidden, other) = await AgentSessionActor.run {
            let hidden = scope.makeSession(tabID: UUID()), other = scope.makeSession(tabID: UUID())
            hidden.selectedAgent = .cursor
            other.selectedAgent = .claudeCode
            hidden.installPersistentSessionBinding(.init(tabID: hidden.tabID, sessionID: sessionID, workspaceID: UUID()))
            hidden.recordRestorationAuthoritative(.persistedPayloadApplied)
            scope.replaceSessions([hidden.tabID: hidden, other.tabID: other])
            return (hidden, other)
        }

        let settings = try makeSettings([.cursor: true, .devin: true])
        let reconciler = makeReconciler(settings, manager: manager)
        reconciler.start()
        await settleAsyncReconciliation()
        await deliverRunStates(of: sessionID)
        settings.setFeatures([.devin: false])
        await settleAsyncReconciliation()
        XCTAssertFalse(retired.contains(hidden.tabID), "Another provider's switch does not retire this chat")

        settings.setFeatures([.cursor: false])
        try await AsyncTestWait.waitUntil("disabled cursor feature retires shown and hidden chats") {
            self.retired.contains(shown.tabID) && self.retired.contains(hidden.tabID)
        }
        await settleAsyncReconciliation()
        // The runtime store is process-wide, so chats left by other suites can appear here too.
        for tab in [shown.tabID, hidden.tabID] {
            XCTAssertEqual(retired.count(where: { $0 == tab }), 1)
        }
        XCTAssertFalse(retired.contains(other.tabID))

        // The turn that was running at the switch has ended.
        retired = []
        await deliverRunStates(of: sessionID)
        try await AsyncTestWait.waitUntil("ended turn retires hidden cursor chat") {
            self.retired.contains(hidden.tabID)
        }

        retired = []
        settings.setFeatures([.cursor: true])
        await deliverRunStates(of: sessionID)
        await settleAsyncReconciliation()
        XCTAssertFalse(retired.contains(hidden.tabID))
    }

    // MARK: - Helpers

    private func makeSettings(_ choices: [OptionalFeature: Bool]) throws -> GlobalSettingsStore {
        let suite = "OptionalFeatureReconcilerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = GlobalSettingsStore(
            defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json"))
        )
        settings.setFeatures(choices)
        return settings
    }

    private func makeManager() -> WindowStatesManager {
        .makeForTesting(windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    private func makeReconciler(
        _ settings: GlobalSettingsStore, manager: WindowStatesManager? = nil, workers: [OptionalFeature] = []
    ) -> OptionalFeatureReconciler {
        let manager = manager ?? makeManager()
        addTeardownBlock { @MainActor in withExtendedLifetime(manager) {} }
        return OptionalFeatureReconciler(
            settings: settings, manager: manager,
            workers: Dictionary(uniqueKeysWithValues: workers.map { feature in
                (feature, .init(
                    start: { [unowned self] in events.append("start \(feature)") },
                    stop: { [unowned self] in events.append("stop \(feature)") }
                ))
            }),
            retireProvider: { [unowned self] session, _ in retired.append(session.tabID) }
        )
    }

    private func makeRetainedScope() async -> AgentSessionRuntimeStore.Scope {
        let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
        let host = AgentSessionRuntimeHost(
            route: route,
            codexCoordinator: .init(
                windowID: route.identity.routeID, runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
                codexControllerFactory: { _, _, _, _, _, _, _, _, _ in preconditionFailure("A switch must not start a provider") },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                shouldManageCodexTooling: false, codexHookApprovalSettings: GlobalSettingsStore.shared
            ),
            claudeCoordinator: .init(windowID: route.identity.routeID, workspacePathProvider: { _ in nil }),
            providerResources: .live(), runRoutingCleaner: { _, _, _ in }, runToolCanceller: { _, _ in 0 }
        )
        let scope = await AgentSessionActor.run {
            host.finishBootstrapSetupIfNeeded()
            host.scope.retainExecutableHost()
            return host.scope
        }
        addTeardownBlock {
            let drain = await AgentSessionActor.run {
                host.scope.replaceSessions([:])
                let drain = host.beginRetirement(adapters: .init(
                    managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
                    captureProvider: { _ in throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
                ))
                drain.attemptRecovery()
                return drain
            }
            _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
        }
        return scope
    }

    /// Run-state changes are published asynchronously across `@AgentSessionActor` and `@MainActor`.
    private func deliverRunStates(of sessionID: UUID) async {
        await AgentSessionActor.run {
            AgentSessionRuntimeStore.shared.invalidateWriterRunState(sessionID: sessionID)
        }
        await settleAsyncReconciliation()
    }

    private func settleAsyncReconciliation() async {
        for _ in 0 ..< 3 {
            await AgentSessionActor.run {}
            await Task.yield()
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }
    }
}
