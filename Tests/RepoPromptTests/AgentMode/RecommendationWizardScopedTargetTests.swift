import Combine
import os
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

@MainActor
final class RecommendationWizardScopedTargetTests: XCTestCase {
    func testEditingScopeResolverMapsInheritanceToGlobalOrWorkspace() {
        let workspaceID = UUID()

        XCTAssertEqual(
            AgentModelsEditingScope.resolve(
                workspaceID: nil,
                inheritanceMode: .useWorkspaceOverrides
            ),
            .global
        )
        XCTAssertEqual(
            AgentModelsEditingScope.resolve(
                workspaceID: workspaceID,
                inheritanceMode: .useGlobalSettings
            ),
            .global
        )
        XCTAssertEqual(
            AgentModelsEditingScope.resolve(
                workspaceID: workspaceID,
                inheritanceMode: .useWorkspaceOverrides
            ),
            .workspace(workspaceID)
        )
    }

    func testPassiveBurstDefersUntilRevealAndPreservesStep() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Project", repoPaths: [])
        let manager = makeWorkspaceManager(workspaces: [workspace], store: fixture.store)
        let visible = CurrentValueSubject<Bool, Never>(false)
        let wizard = RecommendationWizardViewModel(
            engine: fixture.engine, settingsStore: fixture.store, workspaceManager: manager,
            presentationVisibility: visible.eraseToAnyPublisher()
        )
        defer { withExtendedLifetime(manager) {} }
        wizard.goToStep(.summary)
        var results = 0
        let observation = wizard.$recommendations.dropFirst().sink { _ in results += 1 }
        defer { observation.cancel() }
        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        for raw in [AIModel.claude4Sonnet.rawValue, recommended] {
            fixture.store.setGlobalAgentModelsProfile(
                AgentModelsSettingsProfile(planningModelRaw: raw, preferredComposeModelRaw: raw),
                contextBuilderWriteIntent: .preserveExistingOwnership
            )
            NotificationCenter.default.post(name: .recommendationsShouldRefresh, object: nil)
            wizard.flushPassiveRefresh()
        }
        XCTAssertEqual(results, 0)
        visible.send(true)
        XCTAssertEqual(results, 1)
        XCTAssertEqual(wizard.currentStep, .summary)
        XCTAssertEqual(wizard.recommendations.chatModel?.alreadySatisfied, true)
        visible.send(false)
        visible.send(true)
        wizard.flushPassiveRefresh()
        XCTAssertEqual(results, 1)
    }

    func testHiddenWizardHonorsPopoverExplicitRefreshAndTargetReplacement() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Project", repoPaths: [])
        let manager = makeWorkspaceManager(workspaces: [workspace], store: fixture.store)
        let visible = CurrentValueSubject<Bool, Never>(false)
        var open = true
        let wizard = RecommendationWizardViewModel(
            engine: fixture.engine, settingsStore: fixture.store, workspaceManager: manager,
            presentationVisibility: visible.eraseToAnyPublisher(), isPopoverPresented: { open }
        )
        defer { withExtendedLifetime(manager) {} }
        var results = 0
        let observation = wizard.$recommendations.dropFirst().sink { _ in results += 1 }
        defer { observation.cancel() }
        NotificationCenter.default.post(name: .recommendationsShouldRefresh, object: nil)
        wizard.flushPassiveRefresh()
        XCTAssertEqual(results, 1)
        open = false
        NotificationCenter.default.post(name: .recommendationsShouldRefresh, object: nil)
        wizard.flushPassiveRefresh()
        wizard.refresh()
        visible.send(true)
        XCTAssertEqual(results, 2)
        visible.send(false)
        NotificationCenter.default.post(name: .recommendationsShouldRefresh, object: nil)
        wizard.flushPassiveRefresh()
        wizard.markCompleted()
        XCTAssertFalse(fixture.engine.hasCompletedRecently(workspaceID: workspace.id))
        XCTAssertEqual(results, 3)
        NotificationCenter.default.post(name: .recommendationsShouldRefresh, object: nil)
        fixture.store.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspace.id, mode: .useWorkspaceOverrides)
        XCTAssertEqual(wizard.target?.scope, .workspace(workspace.id))
        XCTAssertFalse(wizard.canApplyRecommendations, "A hidden window waits to compute its new target")
        let afterSwitch = results
        visible.send(true)
        wizard.flushPassiveRefresh()
        XCTAssertEqual(results, afterSwitch + 1)
        XCTAssertTrue(wizard.canApplyRecommendations)
        XCTAssertEqual(wizard.currentStep, .intro)
    }

    func testHiddenOverrideKeepsActionsForUnrelatedGlobalEditAndRunsWorkspaceCreationRefresh() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Project", repoPaths: [])
        fixture.store.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspace.id, mode: .useWorkspaceOverrides)
        let manager = makeWorkspaceManager(workspaces: [workspace], store: fixture.store)
        let wizard = RecommendationWizardViewModel(
            engine: fixture.engine, settingsStore: fixture.store, workspaceManager: manager,
            presentationVisibility: Just(false).eraseToAnyPublisher()
        )
        defer { withExtendedLifetime(manager) {} }
        let profile = AgentModelsSettingsProfile(planningModelRaw: AIModel.gpt4o.rawValue)
        fixture.store.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .userInitiated)
        NotificationCenter.default.post(
            name: .recommendationsShouldRefresh, object: nil,
            userInfo: AgentModelsSettingsNotification.userInfo(scope: .global)
        )
        wizard.flushPassiveRefresh()
        wizard.markCompleted()
        XCTAssertTrue(fixture.engine.hasCompletedRecently(workspaceID: workspace.id))
        let saved = fixture.store.globalAgentModelsProfile()
        XCTAssertTrue(fixture.store.hasUserSetGlobalContextBuilderAgentDefaults)
        wizard.goToStep(.summary)
        wizard.autoApplyForNewWorkspace(workspaceID: workspace.id)
        XCTAssertEqual(wizard.currentStep, .intro)
        XCTAssertEqual(fixture.store.globalAgentModelsProfile(), saved)
    }

    #if DEBUG
        func testTwoProfileEditsShareWizardResultButEmitSeparateAggregates() async throws {
            let (store, engine) = try autoreleasepool {
                let fixture = try makeFixture()
                return (fixture.store, fixture.engine)
            }
            XCTAssertNil(engine.apiSettingsViewModel)
            let workspace = WorkspaceModel(name: "Project", repoPaths: [])
            let api = makeOfflineAPISettings()
            let manager = makeWorkspaceManager(workspaces: [workspace], store: store, api: api)
            let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, workspaceID: workspace.id, settingsStore: store)
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            let wizard = RecommendationWizardViewModel(engine: engine, settingsStore: store, workspaceManager: manager, windowID: 7)
            var results = 0
            let observation = wizard.$recommendations.dropFirst().sink { _ in results += 1 }
            let lines = OSAllocatedUnfairLock(initialState: [String]())
            let delivered = expectation(description: "One aggregate for each edit after shared delivery")
            delivered.expectedFulfillmentCount = 2
            StartupPhaseLog.installForTesting(.init(
                uptime: { 1 }, processStartUptime: 0,
                emit: { line in
                    guard line.hasPrefix("phase=recommendationEdit ") else { return }
                    lines.withLock { $0.append(line) }
                    delivered.fulfill()
                }
            ))
            defer {
                StartupPhaseLog.resetForTesting()
                observation.cancel()
                api.prepareForWindowClose()
                withExtendedLifetime((manager, wizard, editor)) {}
            }
            editor.setOracleModel(raw: AIModel.gpt4o.rawValue)
            editor.addOracle()
            await fulfillment(of: [delivered], timeout: 10)
            XCTAssertEqual(results, 1)
            let records = lines.withLock { $0 }
            XCTAssertEqual(records.count, 2)
            for record in records {
                XCTAssertNotNil(record.wholeMatch(of: #/^phase=recommendationEdit boundary=event( [a-z_]+=\d+)+$/#))
                let fields = Dictionary(uniqueKeysWithValues: record.split(separator: " ").compactMap { item -> (String, Int)? in
                    let pair = item.split(separator: "=")
                    guard pair.count == 2, let value = Int(pair[1]) else { return nil }
                    return (String(pair[0]), value)
                })
                XCTAssertEqual(fields["published"], 4)
                XCTAssertEqual(fields["accepted"], 1)
                XCTAssertEqual(fields["deferred"], 0)
                XCTAssertEqual(fields["window"], 7)
                XCTAssertEqual(try XCTUnwrap(fields["work_max_ms"]), try XCTUnwrap(fields["work_ms"]))
                XCTAssertNotNil(fields["queue_max_ms"])
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(fields["last_result_ms"]), try XCTUnwrap(fields["setter_ms"]))
            }
            await store.settleDeferredProfileSavesForTermination()
        }

        func testEditTraceKeepsSlowestWindowBeforeRoundingAndOmitsUnknownOrdinal() {
            let lines = OSAllocatedUnfairLock(initialState: [String]())
            StartupPhaseLog.installForTesting(.init(
                uptime: { 1 }, processStartUptime: 0,
                emit: { line in
                    guard line.hasPrefix("phase=recommendationEdit ") else { return }
                    lines.withLock { $0.append(line) }
                }
            ))
            defer { StartupPhaseLog.resetForTesting() }
            for ordinal in [9, 0] {
                let trace = RecommendationEditTrace()
                trace.recordWork(since: 1, until: 1.0041, windowID: 2)
                trace.recordWork(since: 2, until: 2.0044, windowID: ordinal)
                trace.recordWork(since: 3, until: 3.001, windowID: 3)
            }
            let records = lines.withLock { $0 }
            XCTAssertEqual(records.count, 2)
            XCTAssertTrue(records.first?.contains(" window=9 ") == true)
            XCTAssertFalse(records.last?.contains(" window=") == true)
            for record in records {
                XCTAssertTrue(record.split(separator: " ").contains("work_max_ms=4"))
            }
        }
    #endif

    func testWorkspaceFallbackRefreshesOnlyMatchingWizardAmong51() async throws {
        // Release the engine's weakly held API before subscribing to isolate the settings debounce.
        let (store, engine) = try autoreleasepool {
            let fixture = try makeFixture()
            return (fixture.store, fixture.engine)
        }
        XCTAssertNil(engine.apiSettingsViewModel)
        let workspaces = (0 ..< 51).map { WorkspaceModel(name: "Project \($0)", repoPaths: []) }
        let source = workspaces[0]
        store.setWorkspaceAgentModelsProfile(workspaceID: source.id, profile: AgentModelsSettingsProfile())
        let api = makeOfflineAPISettings()
        let managers = workspaces.map { makeWorkspaceManager(workspaces: [$0], store: store, api: api) }
        // Drain the prompt's initial provider availability replay before installing observers.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let wizards = managers.enumerated().map { index, manager in
            RecommendationWizardViewModel(engine: engine, settingsStore: store, workspaceManager: manager, windowID: index)
        }
        var observations = Set<AnyCancellable>()
        defer { withExtendedLifetime((managers, wizards, observations)) {} }

        let matching = expectation(description: "Workspace fallback refreshed its wizard")
        let unexpected = expectation(description: "No duplicate or unrelated refresh")
        unexpected.isInverted = true
        var refreshed: [Int] = []
        for (index, wizard) in wizards.enumerated() {
            wizard.$recommendations.dropFirst().sink { _ in
                refreshed.append(index)
                if index == 0 { matching.fulfill() }
                if refreshed.count == 2 { unexpected.fulfill() }
            }.store(in: &observations)
        }

        let prompt = managers[0].promptViewModel
        prompt.fileManager.setCurrentWorkspaceID(source.id)
        prompt.setAvailableModels([.claude4Sonnet])
        prompt.pickDiffCapableFallback()
        XCTAssertEqual(store.workspaceAgentModelsProfile(for: source.id)?.preferredComposeModelRaw, AIModel.claude4Sonnet.rawValue)
        await fulfillment(of: [matching], timeout: 3)
        // Observe the rest of the 100 ms debounce wave even if the matching wizard fired first.
        await fulfillment(of: [unexpected], timeout: 0.2)
        XCTAssertEqual(refreshed, [0])
        observations.removeAll()

        let global = expectation(description: "Global changes reach both inherited and overridden workspaces")
        global.expectedFulfillmentCount = wizards.count
        var globalRecipients = Set<Int>()
        for (index, wizard) in wizards.enumerated() {
            wizard.$recommendations.dropFirst().sink { _ in
                if globalRecipients.insert(index).inserted { global.fulfill() }
            }.store(in: &observations)
        }
        store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(planningModelRaw: AIModel.claude4Sonnet.rawValue),
            contextBuilderWriteIntent: .preserveExistingOwnership
        )
        await fulfillment(of: [global], timeout: 3)
        XCTAssertEqual(globalRecipients, Set(wizards.indices))
    }

    func testLateProfileCompanionOnlyRefreshesWhenStoreDeliveryWasMissing() async throws {
        let (store, engine) = try autoreleasepool {
            let fixture = try makeFixture()
            return (fixture.store, fixture.engine)
        }
        XCTAssertNil(engine.apiSettingsViewModel)
        let workspace = WorkspaceModel(name: "Source", repoPaths: [])
        let api = makeOfflineAPISettings()
        let manager = makeWorkspaceManager(workspaces: [workspace], store: store, api: api)
        let editor = AgentModelsSettingsViewModel(apiSettingsVM: api, workspaceID: workspace.id, settingsStore: store)
        func drainCompanion() async {
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }
        await drainCompanion()
        let visibility = CurrentValueSubject<Bool, Never>(true)
        let wizard = RecommendationWizardViewModel(
            engine: engine, settingsStore: store, workspaceManager: manager, windowID: 7,
            presentationVisibility: visibility.eraseToAnyPublisher()
        )
        var results = 0
        let observation = wizard.$recommendations.dropFirst().sink { _ in results += 1 }
        defer {
            observation.cancel()
            api.prepareForWindowClose()
            withExtendedLifetime((editor, wizard, manager)) {}
        }

        for mode in [AgentModelsInheritanceMode.useGlobalSettings, .useWorkspaceOverrides] {
            editor.setInheritanceMode(mode)
            await drainCompanion()
            wizard.flushPassiveRefresh()
            results = 0
            editor.setOracleModel(raw: AIModel.gpt4o.rawValue)
            wizard.flushPassiveRefresh()
            XCTAssertEqual(results, 1)
            await drainCompanion()
            wizard.flushPassiveRefresh()
            XCTAssertEqual(results, 1)

            visibility.send(false)
            editor.setOracleModel(raw: AIModel.gpt61SolHigh.rawValue)
            wizard.flushPassiveRefresh()
            visibility.send(true)
            XCTAssertEqual(results, 2)
            await drainCompanion()
            wizard.flushPassiveRefresh()
            XCTAssertEqual(results, 2)
        }

        store.eventHandler = { _, _ in }
        editor.setOracleModel(raw: AIModel.gpt4o.rawValue)
        wizard.flushPassiveRefresh()
        XCTAssertEqual(results, 2)
        await drainCompanion()
        wizard.flushPassiveRefresh()
        XCTAssertEqual(results, 3)
        NotificationCenter.default.post(
            name: .recommendationsShouldRefresh, object: nil,
            userInfo: AgentModelsSettingsNotification.userInfo(scope: .global)
        )
        wizard.flushPassiveRefresh()
        XCTAssertEqual(results, 4)

        // An unrelated scope posted during the write cannot cover this workspace.
        store.eventHandler = { _, source in
            NotificationCenter.default.post(
                name: .agentModelsSettingsDidChange, object: source,
                userInfo: AgentModelsSettingsNotification.userInfo(scope: .workspace(UUID()))
            )
        }
        editor.setOracleModel(raw: AIModel.gpt61SolHigh.rawValue)
        await drainCompanion()
        wizard.flushPassiveRefresh()
        XCTAssertEqual(results, 5)

        // The same scope on another store is an independent notification.
        let other = try makeFixture().store
        store.eventHandler = { _, _ in
            other.postAgentModelsSettingsDidChange(scope: .workspace(workspace.id))
        }
        editor.setOracleModel(raw: AIModel.gpt4o.rawValue)
        wizard.flushPassiveRefresh()
        XCTAssertEqual(results, 6)
        await drainCompanion()
        wizard.flushPassiveRefresh()
        XCTAssertEqual(results, 7)
        await store.settleDeferredProfileSavesForTermination()
    }

    func testCompanionEventsRespectWorkspaceAndGlobalDestinations() async throws {
        let (store, engine) = try autoreleasepool {
            let fixture = try makeFixture()
            return (fixture.store, fixture.engine)
        }
        XCTAssertNil(engine.apiSettingsViewModel)
        let source = WorkspaceModel(name: "Source", repoPaths: [])
        let other = WorkspaceModel(name: "Other", repoPaths: [])
        let api = makeOfflineAPISettings()
        let managers = [source, other].map { makeWorkspaceManager(workspaces: [$0], store: store, api: api) }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let wizards = managers.enumerated().map { index, manager in
            RecommendationWizardViewModel(engine: engine, settingsStore: store, workspaceManager: manager, windowID: index)
        }
        defer { withExtendedLifetime((managers, wizards)) {} }

        func check(_ name: Notification.Name, info: [String: Any], recipients: Set<Int>) async {
            let matching = expectation(description: "Expected recipients for \(name.rawValue)")
            matching.expectedFulfillmentCount = recipients.count
            let unexpected = recipients.count < wizards.count
                ? expectation(description: "No unrelated wizard refresh")
                : nil
            unexpected?.isInverted = true
            var observed = Set<Int>()
            let subscriptions = wizards.enumerated().map { index, wizard in
                wizard.$recommendations.dropFirst().sink { _ in
                    guard observed.insert(index).inserted else { return }
                    if recipients.contains(index) {
                        matching.fulfill()
                    } else {
                        unexpected?.fulfill()
                    }
                }
            }
            defer { withExtendedLifetime(subscriptions) {} }
            NotificationCenter.default.post(name: name, object: nil, userInfo: info)
            await fulfillment(of: [matching], timeout: 3)
            if let unexpected {
                await fulfillment(of: [unexpected], timeout: 0.2)
            }
            XCTAssertEqual(observed, recipients)
        }

        let local = AgentModelsSettingsNotification.userInfo(scope: .workspace(source.id))
        let global = AgentModelsSettingsNotification.userInfo(scope: .global, sourceWorkspaceID: source.id)
        await check(.recommendationsShouldRefresh, info: local, recipients: [0])
        await check(.recommendationsDidApply, info: local, recipients: [0])
        await check(.recommendationsShouldRefresh, info: [AgentModelsSettingsNotification.workspaceIDKey: other.id], recipients: [1])
        await check(.recommendationsDidApply, info: global, recipients: [0, 1])
        await check(.recommendationsShouldRefresh, info: [:], recipients: [0, 1])
    }

    func testQuickApplyGlobalTargetPreservesWorkspaceProfileAndUsesWorkspaceBookkeeping() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Global Project", repoPaths: [])
        let sentinel = AIModel.claude4Sonnet.rawValue
        fixture.store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            ),
            contextBuilderWriteIntent: .preserveExistingOwnership
        )
        fixture.store.setWorkspaceAgentModelsProfile(
            workspaceID: workspace.id,
            profile: AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            )
        )
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: workspace.id,
            mode: .useGlobalSettings
        )
        let manager = makeWorkspaceManager(workspaces: [workspace])
        let viewModel = RecommendationWizardViewModel(
            engine: fixture.engine,
            settingsStore: fixture.store,
            workspaceManager: manager
        )
        var receivedNotifications: [Notification] = []
        let notificationCancellable = NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .filter { ($0.object as? RecommendationWizardViewModel) === viewModel }
            .sink { receivedNotifications.append($0) }
        defer { notificationCancellable.cancel() }

        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Global settings")
        XCTAssertTrue(viewModel.canApplyRecommendations)
        XCTAssertTrue(viewModel.applyActionScopeLabels.contains("Agent Models: Global settings"))
        XCTAssertTrue(viewModel.applyActionScopeLabels.contains("MCP Presets: Global settings"))

        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        viewModel.applyAllRecommendations()

        XCTAssertEqual(fixture.store.globalAgentModelsProfile().planningModelRaw, recommended)
        XCTAssertEqual(
            fixture.store.workspaceAgentModelsProfile(for: workspace.id)?.planningModelRaw,
            sentinel
        )
        XCTAssertTrue(fixture.engine.hasCompletedRecently(workspaceID: workspace.id))
        XCTAssertEqual(receivedNotifications.count, 1)
        let notification = try XCTUnwrap(receivedNotifications.first)
        XCTAssertEqual(
            notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String,
            AgentModelsSettingsNotification.Scope.global.rawValue
        )
        XCTAssertEqual(notification.userInfo?[AgentModelsSettingsNotification.sourceWorkspaceIDKey] as? UUID, workspace.id)
        XCTAssertNil(notification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey])
    }

    func testWorkspaceProfileWriteRejectsQuickApplyBeforeDebounce() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Scoped Project", repoPaths: [])
        fixture.store.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspace.id, mode: .useWorkspaceOverrides)
        let manager = makeWorkspaceManager(workspaces: [workspace], store: fixture.store)
        let wizard = RecommendationWizardViewModel(engine: fixture.engine, settingsStore: fixture.store, workspaceManager: manager)
        let external = AIModel.claude4Sonnet.rawValue
        fixture.store.setWorkspaceAgentModelsProfile(
            workspaceID: workspace.id,
            profile: AgentModelsSettingsProfile(planningModelRaw: external)
        )

        wizard.applyAllRecommendations()
        XCTAssertEqual(fixture.store.workspaceAgentModelsProfile(for: workspace.id)?.planningModelRaw, external)
        XCTAssertFalse(fixture.engine.hasCompletedRecently(workspaceID: workspace.id))

        // The rejected action refreshed the wizard. A different workspace cannot stale it again.
        fixture.store.setWorkspaceAgentModelsProfile(workspaceID: UUID(), profile: AgentModelsSettingsProfile())
        wizard.applyAllRecommendations()
        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        XCTAssertEqual(fixture.store.workspaceAgentModelsProfile(for: workspace.id)?.planningModelRaw, recommended)
    }

    func testInheritanceChangeRecomputesWorkspaceTargetBeforeQuickApply() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Scoped Project", repoPaths: [])
        let sentinel = AIModel.claude4Sonnet.rawValue
        fixture.store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            ),
            contextBuilderWriteIntent: .preserveExistingOwnership
        )
        fixture.store.setWorkspaceAgentModelsProfile(
            workspaceID: workspace.id,
            profile: AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            )
        )
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: workspace.id,
            mode: .useGlobalSettings
        )
        let manager = makeWorkspaceManager(workspaces: [workspace])
        let viewModel = RecommendationWizardViewModel(
            engine: fixture.engine,
            settingsStore: fixture.store,
            workspaceManager: manager
        )
        var receivedNotifications: [Notification] = []
        let notificationCancellable = NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .filter { ($0.object as? RecommendationWizardViewModel) === viewModel }
            .sink { receivedNotifications.append($0) }
        defer { notificationCancellable.cancel() }

        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Global settings")
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: workspace.id,
            mode: .useWorkspaceOverrides
        )

        XCTAssertEqual(viewModel.currentStep, .intro)
        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Workspace — Scoped Project")
        XCTAssertTrue(viewModel.canApplyRecommendations)

        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        viewModel.applyAllRecommendations()

        XCTAssertEqual(fixture.store.globalAgentModelsProfile().planningModelRaw, sentinel)
        XCTAssertEqual(
            fixture.store.workspaceAgentModelsProfile(for: workspace.id)?.planningModelRaw,
            recommended
        )
        XCTAssertEqual(receivedNotifications.count, 2)
        let workspaceNotification = try XCTUnwrap(receivedNotifications.first { notification in
            notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String
                == AgentModelsSettingsNotification.Scope.workspace.rawValue
        })
        let globalNotification = try XCTUnwrap(receivedNotifications.first { notification in
            notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String
                == AgentModelsSettingsNotification.Scope.global.rawValue
        })
        XCTAssertEqual(
            workspaceNotification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey] as? UUID,
            workspace.id
        )
        XCTAssertNil(globalNotification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey])
        for notification in receivedNotifications {
            XCTAssertEqual(
                notification.userInfo?[AgentModelsSettingsNotification.sourceWorkspaceIDKey] as? UUID,
                workspace.id
            )
        }
    }

    func testSettingsBulkApplySeparatesWorkspaceEditsFromGlobalPresetExposure() throws {
        let fixture = try makeFixture()
        let workspaceID = UUID()
        fixture.store.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: AgentModelsSettingsProfile())
        fixture.store.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useWorkspaceOverrides)
        fixture.store.setMCPShowModelPresets(true)
        fixture.store.setMCPTemporarilyDisablePresets(false)
        let center = NotificationCenter()
        let settings = AgentModelsSettingsViewModel(
            apiSettingsVM: fixture.apiSettings,
            workspaceID: workspaceID,
            settingsManager: fixture.store,
            settingsStore: fixture.store,
            notificationCenter: center
        )
        XCTAssertNotNil(settings.recommendations.chatModel)
        XCTAssertEqual(settings.recommendations.mcpPresetExposure?.shouldTemporarilyDisablePresets, true)
        // Another window turned off the entire feature after the cached recommendation.
        fixture.store.setMCPShowModelPresets(false)
        var events: [Notification] = []
        let subscription = center.publisher(for: .recommendationsDidApply).sink { events.append($0) }
        defer { subscription.cancel() }

        settings.applyAllRecommendations(includePresetExposure: true)

        XCTAssertTrue(fixture.store.mcpShowModelPresets())
        XCTAssertTrue(fixture.store.mcpTemporarilyDisablePresets())
        XCTAssertEqual(events.count, 2)
        let first = try XCTUnwrap(events.first?.userInfo)
        let last = try XCTUnwrap(events.last?.userInfo)
        XCTAssertEqual(first[AgentModelsSettingsNotification.workspaceIDKey] as? UUID, workspaceID)
        XCTAssertEqual(last[AgentModelsSettingsNotification.scopeKey] as? String, AgentModelsSettingsNotification.Scope.global.rawValue)
        XCTAssertNil(last[AgentModelsSettingsNotification.workspaceIDKey])
        XCTAssertEqual(last[AgentModelsSettingsNotification.sourceWorkspaceIDKey] as? UUID, workspaceID)
        XCTAssertEqual(last["reason"] as? String, "agent_models.apply_all_recommendations")
    }

    func testPresetOnlyWorkspaceTargetNotifiesGlobalScope() throws {
        let fixture = try makeFixture()
        let workspace = WorkspaceModel(name: "Preset Project", repoPaths: [])
        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        fixture.store.setWorkspaceAgentModelsProfile(
            workspaceID: workspace.id,
            profile: AgentModelsSettingsProfile(
                planningModelRaw: recommended,
                preferredComposeModelRaw: recommended
            )
        )
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: workspace.id,
            mode: .useWorkspaceOverrides
        )
        let manager = makeWorkspaceManager(workspaces: [workspace])
        let viewModel = RecommendationWizardViewModel(
            engine: fixture.engine,
            settingsStore: fixture.store,
            workspaceManager: manager
        )
        var receivedNotifications: [Notification] = []
        let notificationCancellable = NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .filter { ($0.object as? RecommendationWizardViewModel) === viewModel }
            .sink { receivedNotifications.append($0) }
        defer { notificationCancellable.cancel() }

        XCTAssertEqual(viewModel.applyActionScopeLabels, [viewModel.mcpPresetsScopeLabel])
        viewModel.nextStep()
        XCTAssertEqual(viewModel.currentStep, .presets)

        viewModel.applyCurrentStep()

        XCTAssertTrue(fixture.store.mcpShowModelPresets())
        XCTAssertTrue(fixture.store.mcpTemporarilyDisablePresets())
        XCTAssertEqual(receivedNotifications.count, 1)
        let notification = try XCTUnwrap(receivedNotifications.first)
        XCTAssertEqual(
            notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String,
            AgentModelsSettingsNotification.Scope.global.rawValue
        )
        XCTAssertNil(notification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey])
        XCTAssertEqual(
            notification.userInfo?[AgentModelsSettingsNotification.sourceWorkspaceIDKey] as? UUID,
            workspace.id
        )
    }

    func testWorkspaceSwitchCannotApplyPreviousWorkspaceRecommendations() throws {
        let fixture = try makeFixture()
        let first = WorkspaceModel(name: "First", repoPaths: [])
        let second = WorkspaceModel(name: "Second", repoPaths: [])
        let sentinel = AIModel.claude4Sonnet.rawValue
        fixture.store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(
                planningModelRaw: sentinel,
                preferredComposeModelRaw: sentinel
            ),
            contextBuilderWriteIntent: .preserveExistingOwnership
        )
        for workspaceID in [first.id, second.id] {
            fixture.store.setWorkspaceAgentModelsProfile(
                workspaceID: workspaceID,
                profile: AgentModelsSettingsProfile(
                    planningModelRaw: sentinel,
                    preferredComposeModelRaw: sentinel
                )
            )
        }
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: first.id,
            mode: .useGlobalSettings
        )
        fixture.store.setWorkspaceAgentModelsInheritanceMode(
            workspaceID: second.id,
            mode: .useWorkspaceOverrides
        )
        let manager = makeWorkspaceManager(workspaces: [first, second])
        let viewModel = RecommendationWizardViewModel(
            engine: fixture.engine,
            settingsStore: fixture.store,
            workspaceManager: manager
        )

        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Global settings")
        manager.activeWorkspace = second
        XCTAssertEqual(manager.activeWorkspaceID, second.id)

        XCTAssertEqual(viewModel.currentStep, .intro)
        XCTAssertEqual(viewModel.agentModelsScopeLabel, "Agent Models: Workspace — Second")
        XCTAssertTrue(viewModel.canApplyRecommendations)

        let recommended = try recommendedOpenAIModelRaw(from: fixture.engine)
        viewModel.applyAllRecommendations()

        XCTAssertEqual(fixture.store.globalAgentModelsProfile().planningModelRaw, sentinel)
        XCTAssertEqual(
            fixture.store.workspaceAgentModelsProfile(for: first.id)?.planningModelRaw,
            sentinel
        )
        XCTAssertEqual(
            fixture.store.workspaceAgentModelsProfile(for: second.id)?.planningModelRaw,
            recommended
        )
    }

    private func recommendedOpenAIModelRaw(from engine: AutoRecommendationEngine) throws -> String {
        let recommendations = engine.computeRecommendations(
            for: AgentModelsOperationIdentity(sourceWorkspaceID: UUID(), scope: .global),
            enabledProviders: [.openAI]
        )
        return try XCTUnwrap(recommendations.chatModel?.openAIOption?.modelString)
    }

    private func makeFixture() throws -> (
        store: GlobalSettingsStore,
        engine: AutoRecommendationEngine,
        apiSettings: APISettingsViewModel
    ) {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecommendationWizardScopedTargetTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: temp)
        }

        let suiteName = "RecommendationWizardScopedTargetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(
                fileURL: temp.appendingPathComponent("Settings/globalSettings.json")
            )
        )
        store.installApplicationEventBridge()
        store.setGlobalRecommendationProviderFilter([.openAI])
        let apiSettings = makeOfflineAPISettings()
        apiSettings.openAIApiKey = "test-key"
        apiSettings.isOpenAIKeyValid = true
        let engine = AutoRecommendationEngine(
            settingsStore: store,
            profileSettingsManager: store,
            apiSettingsViewModel: apiSettings
        )
        return (store, engine, apiSettings)
    }

    private func makeOfflineAPISettings() -> APISettingsViewModel {
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        return APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
    }

    private func makeWorkspaceManager(
        workspaces: [WorkspaceModel],
        store: GlobalSettingsStore? = nil,
        api: APISettingsViewModel? = nil
    ) -> WorkspaceManagerViewModel {
        let fileManager = WorkspaceFilesViewModel()
        let apiSettings = api ?? makeOfflineAPISettings()
        let prompt = PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1, store: store),
            refreshAvailableModelsOnInit: false
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        manager.workspaces = workspaces
        manager.activeWorkspace = workspaces.first
        return manager
    }
}
