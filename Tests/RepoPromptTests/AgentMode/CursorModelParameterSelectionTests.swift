import AppKit
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptSecureStorage
import RepoPromptSettingsCore
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

@MainActor
final class CursorModelParameterSelectionTests: XCTestCase {
    private var savedLastUsedAgent: Any?
    private var savedLastUsedModelsByAgent: Any?

    override func setUp() {
        super.setUp()
        savedLastUsedAgent = UserDefaults.standard.object(forKey: AgentModeViewModel.lastUsedAgentKey)
        savedLastUsedModelsByAgent = UserDefaults.standard.object(forKey: AgentModeViewModel.lastUsedModelsByAgentKey)
        UserDefaults.standard.removeObject(forKey: AgentModeViewModel.lastUsedAgentKey)
        UserDefaults.standard.removeObject(forKey: AgentModeViewModel.lastUsedModelsByAgentKey)
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        installCursorFixture()
    }

    private func installCursorFixture() {
        AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .cursor)
        // Scripted runtime metadata for picker tests; never a production/offline authority.
        let speed = ACPModelParameterDefinition(
            kind: .speed, configID: "fast", displayName: "Speed",
            choices: [.init(rawValue: "false", displayName: "Standard"), .init(rawValue: "true", displayName: "Fast")],
            currentValueRaw: "true"
        )
        _ = AgentModelCatalogRuntime.shared.acpRegistry.updateDiscoveredModels(
            ACPDiscoveredSessionModels(
                options: [
                    .init(rawValue: "auto", displayName: "Auto", description: nil, isDefault: true),
                    .init(rawValue: "grok-4.6", displayName: "Grok 4.6", description: nil, isDefault: false),
                    .init(rawValue: "composer-2.5", displayName: "Composer 2.5", description: nil, isDefault: false)
                ],
                currentModelRaw: "grok-4.6",
                modelParameterSets: [
                    .init(baseModelRaw: "grok-4.6", parameters: [
                        .init(
                            kind: .thinking,
                            configID: "effort",
                            displayName: "Effort",
                            choices: ["low", "medium", "high", "xhigh"].map {
                                .init(rawValue: $0, displayName: $0 == "xhigh" ? "Extra High" : $0.capitalized)
                            },
                            currentValueRaw: "high"
                        ),
                        speed
                    ]),
                    .init(baseModelRaw: "composer-2.5", parameters: [speed])
                ]
            ), for: .cursor
        )
    }

    override func tearDown() {
        AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .cursor)
        if let savedLastUsedAgent {
            UserDefaults.standard.set(savedLastUsedAgent, forKey: AgentModeViewModel.lastUsedAgentKey)
        } else {
            UserDefaults.standard.removeObject(forKey: AgentModeViewModel.lastUsedAgentKey)
        }
        if let savedLastUsedModelsByAgent {
            UserDefaults.standard.set(savedLastUsedModelsByAgent, forKey: AgentModeViewModel.lastUsedModelsByAgentKey)
        } else {
            UserDefaults.standard.removeObject(forKey: AgentModeViewModel.lastUsedModelsByAgentKey)
        }
        savedLastUsedAgent = nil
        savedLastUsedModelsByAgent = nil
        super.tearDown()
    }

    func testChoiceResolutionPreservesExactWireValuesAndRejectsCaseCollisions() {
        let definition = ACPModelParameterDefinition(
            kind: .speed,
            configID: "Cursor.Fast-Mode",
            displayName: "Speed",
            choices: [
                .init(rawValue: "false", displayName: "Standard"),
                .init(rawValue: "TRUE", displayName: "Fast")
            ],
            currentValueRaw: "false"
        )

        XCTAssertEqual(definition.choice(matching: "TRUE")?.rawValue, "TRUE")
        XCTAssertEqual(definition.choice(matching: "true")?.rawValue, "TRUE")

        let colliding = ACPModelParameterDefinition(
            kind: .thinking,
            configID: "thought_level",
            displayName: "Effort",
            choices: [
                .init(rawValue: "High", displayName: "High"),
                .init(rawValue: "high", displayName: "High exact")
            ],
            currentValueRaw: "High"
        )
        XCTAssertNil(colliding.choice(matching: "HIGH"))
        XCTAssertEqual(colliding.choice(matching: "high")?.rawValue, "high")
    }

    func testPersistedSelectionNormalizationIsNamespacedAndLastWins() {
        let first = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .thinking,
            configID: "thought_level",
            valueRaw: "medium"
        )
        let replacement = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .thinking,
            configID: "thought_level",
            valueRaw: "high"
        )
        let otherModel = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "composer-2.5",
            kind: .thinking,
            configID: "thought_level",
            valueRaw: "low"
        )

        let normalized = ACPModelParameterSelection.normalized([first, otherModel, replacement])
        XCTAssertEqual(normalized.count, 2)
        XCTAssertEqual(normalized.first(where: { $0.baseModelRaw == "grok-4.6" })?.valueRaw, "high")
        XCTAssertEqual(normalized.first(where: { $0.baseModelRaw == "composer-2.5" })?.valueRaw, "low")
    }

    func testPersistedSelectionNormalizationUsesCursorAliasIdentityAndRetainsNewestWireSelection() {
        let first = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "Grok 4.6",
            kind: .thinking,
            configID: "Cursor.Thought-Level",
            valueRaw: "medium"
        )
        let replacement = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .thinking,
            configID: "effort",
            valueRaw: "high"
        )
        let distinctKind = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .speed,
            configID: "Cursor.Thought-Level",
            valueRaw: "true"
        )

        XCTAssertEqual(
            ACPModelParameterSelection.normalized([first, replacement, distinctKind]),
            [replacement, distinctKind]
        )
    }

    func testAgentSessionDecodesMissingParametersAndRoundTripsExactSelections() throws {
        let legacyPayload = #"{"id":"00000000-0000-0000-0000-000000000001","name":"Legacy","savedAt":0,"autoEditEnabled":true}"#
        let legacy = try JSONDecoder().decode(AgentSession.self, from: Data(legacyPayload.utf8))
        XCTAssertTrue(legacy.acpModelParameterSelections.isEmpty)

        let selection = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "Grok 4.6",
            kind: .speed,
            configID: "Cursor.Fast-Mode",
            valueRaw: "FALSE"
        )
        let session = AgentSession(acpModelParameterSelections: [selection])
        let decoded = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded.acpModelParameterSelections, [selection])
    }

    func testLightweightSessionMetadataPreservesCursorModelParameters() {
        let selection = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .thinking,
            configID: "effort",
            valueRaw: "high"
        )
        let session = AgentSession(
            agentKind: AgentProviderKind.cursor.rawValue,
            agentModel: "grok-4.6",
            acpModelParameterSelections: [selection]
        )
        let record = AgentSessionMetadataRecord.record(
            from: session,
            fileURL: URL(fileURLWithPath: "/tmp/cursor-parameters.json"),
            observedFileSize: nil,
            observedFileModificationDate: nil
        )

        XCTAssertEqual(record.agentSessionMeta().acpModelParameterSelections, [selection])
    }

    func testResolverUsesPersistedCursorValueAndHidesControlsForOtherProviders() {
        let persisted = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .thinking,
            configID: "Cursor.Thought-Level",
            valueRaw: "medium"
        )

        let resolved = ACPModelParameterResolver.resolve(
            providerID: .cursor,
            selectedModelRaw: "Grok 4.6",
            persistedSelections: [persisted]
        )
        XCTAssertEqual(resolved.map(\.definition.kind), [.thinking, .speed])
        XCTAssertEqual(resolved.map(\.selectedChoice.rawValue), ["medium", "true"])
        XCTAssertTrue(ACPModelParameterResolver.resolve(
            providerID: .openCode,
            selectedModelRaw: "grok-4.6",
            persistedSelections: [persisted]
        ).isEmpty)
    }

    func testEffectiveSelectionsForwardStoredIntentWithoutMetadataLookup() {
        let stale = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "Grok 4.6",
            kind: .thinking,
            configID: "Cursor.Thought-Level",
            valueRaw: "retired-effort"
        )

        let effective = ACPModelParameterResolver.effectiveSelections(
            providerID: .cursor,
            selectedModelRaw: "Grok 4.6",
            persistedSelections: [stale]
        )

        XCTAssertEqual(effective, [stale])
    }

    func testEffectiveSelectionsOmitOtherProviderAndBaseModelSelections() {
        let active = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .thinking,
            configID: "effort",
            valueRaw: "high"
        )
        let otherModel = ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "composer-2.5",
            kind: .speed,
            configID: "fast",
            valueRaw: "true"
        )
        let otherProvider = ACPModelParameterSelection(
            providerID: .openCode,
            baseModelRaw: "ollama-cloud/kimi-k3",
            kind: .thinking,
            configID: "effort",
            valueRaw: "max"
        )

        let effective = ACPModelParameterResolver.effectiveSelections(
            providerID: .cursor,
            selectedModelRaw: "Grok 4.6",
            persistedSelections: [active, otherModel, otherProvider]
        )

        XCTAssertEqual(effective, [active])
    }

    func testSemanticIdentityCanonicalizesLegacyComposerAlias() {
        let legacy = ACPModelParameterIdentity(
            providerID: .cursor,
            baseModelRaw: "composer-2",
            kind: .speed
        )
        let current = ACPModelParameterIdentity(
            providerID: .cursor,
            baseModelRaw: "composer-2.5",
            kind: .speed
        )

        XCTAssertEqual(legacy, current)
    }

    func testCursorDiscoveryCannotReplaceReleaseCatalogSelectionsInUIFlows() {
        XCTAssertFalse(AgentModeViewModel.test_shouldAdoptDiscoveredPreferredModel(for: .cursor))
        XCTAssertFalse(ContextBuilderAgentViewModel.test_shouldAdoptDiscoveredPreferredModel(for: .cursor))
        XCTAssertTrue(AgentModeViewModel.test_shouldAdoptDiscoveredPreferredModel(for: .openCode))
        XCTAssertTrue(ContextBuilderAgentViewModel.test_shouldAdoptDiscoveredPreferredModel(for: .openCode))
    }

    func testContextBuilderPinTargetRejectsStaleCrossSurfaceModelSelection() {
        XCTAssertNil(ContextBuilderAgentViewModel.test_contextBuilderPinWriteSelection(
            liveAgent: .cursor,
            liveModelRaw: "composer-2.5",
            expectedProviderID: .cursor,
            expectedModelRaw: "grok-4.6"
        ))

        let current = ContextBuilderAgentViewModel.test_contextBuilderPinWriteSelection(
            liveAgent: .cursor,
            liveModelRaw: "grok-4.6",
            expectedProviderID: .cursor,
            expectedModelRaw: "Grok 4.6"
        )
        XCTAssertEqual(current?.agent, .cursor)
        XCTAssertEqual(current?.modelRaw, "grok-4.6")
    }

    func testCursorOracleAndChatMenusPersistExactBracketChoiceAndClearOnlyEffort() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CursorChatMenu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "CursorChatMenu.\(UUID().uuidString)"))
        let store = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json")))
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let service = AIQueriesService(keyManager: keyManager)
        let apiSettings = APISettingsViewModel(aiQueriesService: service, keyManager: keyManager, loadStoredDataOnInit: false)
        apiSettings.isCursorConnected = true
        let prompt = PromptViewModel(fileManager: WorkspaceFilesViewModel(), aiQueriesService: service, apiSettingsViewModel: apiSettings, windowID: -1010, settingsManager: store)
        let base = AIModel.cursorCustom(name: "grok-4.6")
        for isPlanning in [true, false] {
            let speedOnly = AIModel.cursorCustom(name: "grok-4.6[fast=false]").rawValue
            if isPlanning { prompt.planningModelName = speedOnly } else { prompt.preferredModel = speedOnly }
            let destination = isPlanning ? ModelDestination.planningModel(promptVM: prompt) : .chatModel(promptVM: prompt)
            let dropdown = AIModelDropdown(promptViewModel: prompt, showSettingsPopover: .constant(false), destination: destination)
            let menu = NSMenu.stableMenu(from: dropdown.aiModelCursorMenuItems(for: [base]))
            let submenu = try XCTUnwrap(menu.items.first?.submenu)
            let effort = try XCTUnwrap(submenu.items.first { $0.title == "High" })
            _ = try (effort.target as? NSObject)?.perform(XCTUnwrap(effort.action), with: effort)
            let saved = isPlanning ? store.globalAgentModelsProfile().planningModelRaw : store.globalAgentModelsProfile().preferredComposeModelRaw
            XCTAssertEqual(saved, AIModel.cursorCustom(name: "grok-4.6[fast=false,effort=high]").rawValue)
            let refreshed = AIModelDropdown(promptViewModel: prompt, showSettingsPopover: .constant(false), destination: destination)
            let clearMenu = NSMenu.stableMenu(from: refreshed.aiModelCursorMenuItems(for: [base]))
            let clear = try XCTUnwrap(clearMenu.items.first?.submenu?.items.first { $0.title == "Use Runtime Default" })
            _ = try (clear.target as? NSObject)?.perform(XCTUnwrap(clear.action), with: clear)
            XCTAssertEqual(destination.currentRawValue, speedOnly)
        }
    }

    func testPromptViewModelContextBuilderPinRejectsStaleCrossSurfaceModelSelection() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PromptViewModelContextBuilderPinTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "PromptViewModelContextBuilderPinTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        )
        let cursorAgentRaw = AgentProviderKind.cursor.rawValue
        store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(
                contextBuilderAgentRaw: cursorAgentRaw,
                contextBuilderModelsByAgent: [cursorAgentRaw: "grok-4.6"]
            ),
            contextBuilderWriteIntent: .userInitiated
        )

        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let aiQueriesService = AIQueriesService(keyManager: keyManager)
        let apiSettings = APISettingsViewModel(
            aiQueriesService: aiQueriesService,
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        apiSettings.isCursorConnected = true
        apiSettings.test_completeContextBuilderProviderValidation(verifiedProviders: [.cursor])

        let prompt = PromptViewModel(
            fileManager: WorkspaceFilesViewModel(),
            aiQueriesService: aiQueriesService,
            apiSettingsViewModel: apiSettings,
            windowID: -1009,
            settingsManager: store
        )
        XCTAssertEqual(prompt.contextBuilderAgent, .cursor)
        XCTAssertEqual(prompt.contextBuilderAgentModelRaw, "grok-4.6")

        let advertisedPin = ACPModelParameterSelection(
            providerID: .cursor, baseModelRaw: "grok-4.6", kind: .thinking,
            configID: "Cursor.Runtime-Effort", valueRaw: "RuntimeHigh"
        )
        prompt.setContextBuilderModelParameter(
            [advertisedPin], expectedProviderID: .cursor, expectedModelRaw: "grok-4.6", expectedScope: .global
        )
        XCTAssertEqual(store.globalAgentModelsProfile().contextBuilderModelParametersByAgent?[cursorAgentRaw], [advertisedPin])

        var newerProfile = store.globalAgentModelsProfile()
        newerProfile = newerProfile.replacingContextBuilderModel("composer-2.5", for: cursorAgentRaw)
        store.setGlobalAgentModelsProfile(
            newerProfile,
            contextBuilderWriteIntent: .userInitiated
        )
        XCTAssertEqual(prompt.contextBuilderAgentModelRaw, "grok-4.6", "precondition: published cache remains stale")

        prompt.setContextBuilderModelParameter(
            [cursorEffortSelection(valueRaw: "high")],
            expectedProviderID: .cursor,
            expectedModelRaw: "grok-4.6",
            expectedScope: .global
        )

        let finalProfile = store.globalAgentModelsProfile()
        XCTAssertEqual(finalProfile.contextBuilderModelsByAgent?[cursorAgentRaw], "composer-2.5")
        XCTAssertEqual(finalProfile.contextBuilderModelParametersByAgent?[cursorAgentRaw], [advertisedPin])
        XCTAssertTrue(finalProfile.contextBuilderModelParameterSelections(for: .cursor, modelRaw: "composer-2.5").isEmpty)
    }

    func testRetiredInheritedEffortIsReplacedBeforeFreshValidationAndSpeedSurvivesProjection() throws {
        let fresh = ACPDiscoveredSessionModels(
            options: CursorAIModelCatalog.options, currentModelRaw: "grok-4.6",
            modelParameterSets: [.init(baseModelRaw: "grok-4.6", parameters: [
                .init(kind: .thinking, configID: "effort", displayName: "Effort", choices: [.init(rawValue: "low", displayName: "Low")], currentValueRaw: "low"),
                .init(kind: .speed, configID: "fast", displayName: "Speed", choices: [.init(rawValue: "false", displayName: "Standard")], currentValueRaw: "false")
            ])]
        )
        let raw = "grok-4.6[effort=high,fast=false]"
        let specifier = try CursorAIModelCatalog.ModelSpecifier(raw: raw)
        XCTAssertThrowsError(try specifier.selections(in: fresh), "Unsuperseded stale intent still fails closed")
        let inherited = try specifier.selections(in: fresh, excludingConfigIDs: ["effort"])
        XCTAssertEqual(inherited.map(\.configID), ["fast"])
        XCTAssertEqual(inherited.map(\.valueRaw), ["false"])
        let semanticReplacement = try specifier.selections(in: fresh, excludingConfigIDs: ["legacy-effort-id"], supersededKinds: [.thinking])
        XCTAssertEqual(semanticReplacement.map(\.configID), ["fast"], "Legacy explicit selectors supersede by parameter identity")
        _ = AgentModelCatalogRuntime.shared.acpRegistry.updateDiscoveredModels(fresh, for: .cursor)
        let projected = ACPModelParameterResolver.effectiveSelections(providerID: .cursor, selectedModelRaw: raw, persistedSelections: [cursorEffortSelection(valueRaw: "low")])
        XCTAssertEqual(projected.first(where: { $0.kind == .thinking })?.valueRaw, "low")
        XCTAssertEqual(projected.first(where: { $0.kind == .speed })?.valueRaw, "false")
    }

    func testRetainedCursorComposerAuthorityRejectsChangedSessionAndActiveRun() async {
        let viewModel = await makeViewModel()
        let a = await makeInstalledSession(on: viewModel, tabID: UUID(), agent: .cursor, modelRaw: "grok-4.6", applyBindings: false)
        let b = await makeInstalledSession(on: viewModel, tabID: UUID(), agent: .cursor, modelRaw: "grok-4.6", applyBindings: false)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }
        viewModel.test_setCurrentTabIDOverride(a.tabID)
        await applySessionToBindings(a, on: viewModel)
        let retainedSelection: @MainActor () async -> Void = {
            guard viewModel.canMutateCursorComposerModel(expectedSession: a, expectedTabID: a.tabID) else { return }
            viewModel.selectACPModelParameter(self.cursorEffortSelection(valueRaw: "low"))
            await self.flushParameterMutation(a, on: viewModel)
        }
        XCTAssertTrue(viewModel.canMutateCursorComposerModel(expectedSession: a, expectedTabID: a.tabID))
        viewModel.test_setCurrentTabIDOverride(b.tabID)
        await applySessionToBindings(b, on: viewModel)
        await retainedSelection()
        let (aEmptyAfterSwitch, bEmptyAfterSwitch) = await AgentSessionActor.run {
            (a.acpModelParameterSelections.isEmpty, b.acpModelParameterSelections.isEmpty)
        }
        XCTAssertTrue(aEmptyAfterSwitch)
        XCTAssertTrue(bEmptyAfterSwitch)
        viewModel.test_setCurrentTabIDOverride(a.tabID)
        await applySessionToBindings(a, on: viewModel)
        await AgentSessionActor.run { a.runState = .running }
        await syncSessionSnapshot(a, on: viewModel)
        await retainedSelection()
        let aEmptyWhileRunning = await AgentSessionActor.run { a.acpModelParameterSelections.isEmpty }
        XCTAssertTrue(aEmptyWhileRunning)
        await AgentSessionActor.run { a.runState = .idle }
        await syncSessionSnapshot(a, on: viewModel)
        viewModel.test_setMCPControlledTabIDs([a.tabID])
        await retainedSelection()
        let aEmptyWhileControlled = await AgentSessionActor.run { a.acpModelParameterSelections.isEmpty }
        XCTAssertTrue(aEmptyWhileControlled)
        viewModel.test_setMCPControlledTabIDs([])
        await retainedSelection()
        let aFirstValue = await AgentSessionActor.run { a.acpModelParameterSelections.first?.valueRaw }
        XCTAssertEqual(aFirstValue, "low")
        let oldProps = viewModel.makeComposerProps(tabID: a.tabID)
        let replacement = await makeInstalledSession(on: viewModel, tabID: a.tabID, agent: .cursor, modelRaw: "grok-4.6")
        XCTAssertFalse(viewModel.canMutateCursorComposerModel(expectedSession: a, expectedTabID: a.tabID))
        XCTAssertNotEqual(oldProps.submitTarget?.expectedSourceTabSessionIdentity, viewModel.makeComposerProps(tabID: a.tabID).submitTarget?.expectedSourceTabSessionIdentity)
        _ = replacement
    }

    func testCursorEncodedHandoffEffortCanBeChangedAndClearedWithoutLosingSpeed() async {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }
        let session = await makeInstalledSession(
            on: viewModel, tabID: tabID, agent: .cursor, modelRaw: "grok-4.6[fast=false,effort=low]"
        )
        XCTAssertEqual(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.first(where: { $0.kind == .thinking })?.savedValueRaw, "low")
        viewModel.selectACPModelParameter(cursorEffortSelection(valueRaw: "high"))
        await flushParameterMutation(session, on: viewModel)
        XCTAssertEqual(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.first(where: { $0.kind == .thinking })?.savedValueRaw, "high")
        viewModel.clearCursorModelParameter(ACPModelParameterIdentity(providerID: .cursor, baseModelRaw: "grok-4.6", kind: .thinking))
        await flushParameterMutation(session, on: viewModel)
        XCTAssertEqual(viewModel.selectedModelRaw, "grok-4.6[fast=false]")
        let props = viewModel.makeComposerProps(tabID: tabID)
        XCTAssertNil(props.acpModelParameterControls.first(where: { $0.kind == .thinking })?.savedValueRaw)
        XCTAssertEqual(props.acpModelParameterControls.first(where: { $0.kind == .speed })?.savedValueRaw, "false")
    }

    func testActiveCursorRunLocksParameterControlsAndRejectsDefensiveSelection() async {
        AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .cursor)
        defer { AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .cursor) }
        let viewModel = await makeViewModel()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        let session = await makeInstalledSession(
            on: viewModel, tabID: tabID, agent: .cursor, modelRaw: "grok-4.6", runState: .running
        )

        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).areModelControlsDisabled)
        viewModel.selectACPModelParameter(cursorEffortSelection(valueRaw: "high"))
        await flushParameterMutation(session, on: viewModel)
        let selectionsWhileRunning = await AgentSessionActor.run { session.acpModelParameterSelections }
        XCTAssertTrue(selectionsWhileRunning.isEmpty)
        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty)

        installCursorFixture()
        await AgentSessionActor.run { session.runState = .idle }
        await updateBindingsFromSession(session, on: viewModel)
        XCTAssertFalse(viewModel.makeComposerProps(tabID: tabID).areModelControlsDisabled)
        let previousGeneration = await AgentSessionActor.run {
            session.isDirty = false
            return session.persistenceMutationGeneration
        }
        viewModel.selectACPModelParameter(cursorEffortSelection(valueRaw: "high"))
        await flushParameterMutation(session, on: viewModel)
        let (values, isDirty, currentGeneration) = await AgentSessionActor.run {
            (session.acpModelParameterSelections.map(\.valueRaw), session.isDirty, session.persistenceMutationGeneration)
        }
        XCTAssertEqual(values, ["high"])

        XCTAssertTrue(isDirty)
        XCTAssertGreaterThan(currentGeneration, previousGeneration)

        viewModel.test_setMCPControlledTabIDs([tabID])
        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).areModelControlsDisabled)
        viewModel.selectACPModelParameter(cursorSpeedSelection(valueRaw: "true"))
        await flushParameterMutation(session, on: viewModel)
        let valuesAfterControlled = await AgentSessionActor.run {
            session.acpModelParameterSelections.map(\.valueRaw)
        }
        XCTAssertEqual(valuesAfterControlled, ["high"])
    }

    func testCompactParameterControlExposesAccessibleNameAndSelection() {
        let control = AgentComposerModelParameterControlProps(
            providerID: .cursor,
            kind: .thinking,
            baseModelRaw: "grok-4.6",
            configID: "thought_level",
            displayName: "Effort",
            selectedValueRaw: "high",
            selectedDisplayName: "High",
            choices: [
                .init(rawValue: "medium", displayName: "Medium"),
                .init(rawValue: "high", displayName: "High")
            ],
            openCodeDiscoveryKey: nil
        )

        XCTAssertEqual(control.accessibilityLabel, "Effort")
        XCTAssertEqual(control.accessibilityValue, "High")
    }

    func testSelectingKnownCursorModelPublishesLocalControlsSynchronously() async {
        let viewModel = await makeViewModel(workspacePath: "/workspace-a")
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .cursor, modelRaw: "grok-4.6")

        let controls = viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls
        XCTAssertEqual(controls.map(\.displayName), ["Effort", "Speed"])
        XCTAssertEqual(controls.map(\.selectedDisplayName), ["High", "Fast"])
    }

    func testSwitchingKnownCursorModelsImmediatelyReplacesControls() async {
        let viewModel = await makeViewModel(workspacePath: "/workspace-a")
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        let session = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .cursor, modelRaw: "grok-4.6")
        XCTAssertEqual(
            viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.map(\.displayName),
            ["Effort", "Speed"]
        )

        await AgentSessionActor.run { session.selectedModelRaw = "composer-2.5" }
        await applySessionToBindings(session, on: viewModel)
        XCTAssertEqual(
            viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.map(\.displayName),
            ["Speed"]
        )
    }

    func testNonACPComposerHasNoParameterControls() async {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .codexExec, modelRaw: "gpt-5")

        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty)
    }

    func testOpenCodeComposerPublishesEffortControlWhenMetadataExists() async {
        let workspacePath = "/workspace-a"
        let viewModel = await makeViewModel(workspacePath: workspacePath)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")
        installOpenCodeObservation(viewModel, workspacePath: workspacePath)

        let controls = viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls
        XCTAssertEqual(controls.map(\.displayName), ["Effort"])
        XCTAssertEqual(controls.map(\.selectedDisplayName), ["Low"])
    }

    func testComposerShowsUnsupportedSavedACPIntentWithoutInventingChoices() async throws {
        for agent: AgentProviderKind in [.openCode, .cursor] {
            let workspacePath = "/workspace-a"
            let viewModel = await makeViewModel(workspacePath: workspacePath)
            let tabID = UUID()
            viewModel.test_setCurrentTabIDOverride(tabID)
            defer { viewModel.test_setCurrentTabIDOverride(nil) }
            let modelRaw = agent == .openCode ? "ollama-cloud/kimi-k3" : "grok-4.6"
            let session = await makeInstalledSession(on: viewModel, tabID: tabID, agent: agent, modelRaw: modelRaw)
            if agent == .openCode {
                installOpenCodeObservation(viewModel, workspacePath: workspacePath)
            }
            let providerID = try XCTUnwrap(agent.acpProviderID)
            let defaultControl = try XCTUnwrap(viewModel.makeComposerProps().acpModelParameterControls.first)
            XCTAssertFalse(defaultControl.isSavedValueUnavailable)
            let initialEmpty = await AgentSessionActor.run { session.acpModelParameterSelections.isEmpty }
            XCTAssertTrue(initialEmpty)

            let saved = ACPModelParameterSelection(
                providerID: providerID,
                baseModelRaw: modelRaw,
                kind: .thinking,
                configID: "effort",
                valueRaw: "retired-effort"
            )
            await AgentSessionActor.run { session.acpModelParameterSelections = [saved] }
            await syncSessionSnapshot(session, on: viewModel)
            let control = try XCTUnwrap(viewModel.makeComposerProps().acpModelParameterControls.first)
            XCTAssertEqual(control.selectedValueRaw, saved.valueRaw)
            XCTAssertEqual(control.selectedDisplayName, saved.valueRaw)
            XCTAssertTrue(control.isSavedValueUnavailable)
            XCTAssertEqual(control.choices, defaultControl.choices)
            XCTAssertTrue(control.tooltip.contains(saved.valueRaw))
            XCTAssertEqual(control.accessibilityValue, "retired-effort, unavailable")
            let (resolvedModel, persistedSelections) = await AgentSessionActor.run {
                (session.selectedModelRaw, session.acpModelParameterSelections)
            }
            XCTAssertEqual(ACPModelParameterResolver.effectiveSelections(
                providerID: providerID,
                selectedModelRaw: resolvedModel,
                persistedSelections: persistedSelections
            ), [saved])
        }
    }

    func testOpenCodeComposerHasNoControlsWhenMetadataMissing() async {
        let viewModel = await makeViewModel(workspacePath: "/workspace-a")
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "anthropic/claude-sonnet")

        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty)
    }

    func testSelectingDisplayedFallbackCreatesExplicitOpenCodeIntent() async {
        let workspacePath = "/workspace-a"
        let viewModel = await makeViewModel(workspacePath: workspacePath)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        let session = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")
        let initialEmpty = await AgentSessionActor.run { session.acpModelParameterSelections.isEmpty }
        XCTAssertTrue(initialEmpty)

        installOpenCodeObservation(viewModel, workspacePath: workspacePath)
        let discoveryKey = viewModel.makeComposerProps(tabID: tabID)
            .acpModelParameterControls.first?.openCodeDiscoveryKey
        XCTAssertNotNil(discoveryKey)

        viewModel.selectACPModelParameter(
            ACPModelParameterSelection(
                providerID: .openCode,
                baseModelRaw: "ollama-cloud/kimi-k3",
                kind: .thinking,
                configID: "effort",
                valueRaw: "low"
            ),
            openCodeDiscoveryKey: discoveryKey
        )
        await flushParameterMutation(session, on: viewModel)

        let (selectedValues, modelRaw, persistedSelections) = await AgentSessionActor.run {
            (session.acpModelParameterSelections.map(\.valueRaw), session.selectedModelRaw, session.acpModelParameterSelections)
        }
        XCTAssertEqual(selectedValues, ["low"])
        XCTAssertEqual(
            ACPModelParameterResolver.effectiveSelections(
                providerID: .openCode,
                selectedModelRaw: modelRaw,
                persistedSelections: persistedSelections
            ).map(\.valueRaw),
            ["low"]
        )
    }

    func testStaleModelParameterSelectionIsRejected() async {
        let workspacePath = "/workspace-a"
        let viewModel = await makeViewModel(workspacePath: workspacePath)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        let session = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")

        installOpenCodeObservation(viewModel, workspacePath: workspacePath)
        let discoveryKey = viewModel.makeComposerProps(tabID: tabID)
            .acpModelParameterControls.first?.openCodeDiscoveryKey

        // The selection targets a different model than the observation authority, so it must be
        // rejected rather than retargeted to the observed model.
        viewModel.selectACPModelParameter(
            ACPModelParameterSelection(
                providerID: .openCode,
                baseModelRaw: "anthropic/claude-sonnet",
                kind: .thinking,
                configID: "effort",
                valueRaw: "high"
            ),
            openCodeDiscoveryKey: discoveryKey
        )
        await flushParameterMutation(session, on: viewModel)

        let selectionsEmpty = await AgentSessionActor.run { session.acpModelParameterSelections.isEmpty }
        XCTAssertTrue(selectionsEmpty)
    }

    func testOpenCodeParameterActionWithoutDiscoveryKeyIsRejected() async {
        let workspacePath = "/workspace-a"
        let viewModel = await makeViewModel(workspacePath: workspacePath)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        let session = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")
        installOpenCodeObservation(viewModel, workspacePath: workspacePath)

        // A click with no key (or a key that does not match the held observation) never creates
        // intent: metadata arrival alone is not a selection, and a stale menu cannot retarget.
        viewModel.selectACPModelParameter(
            ACPModelParameterSelection(
                providerID: .openCode,
                baseModelRaw: "ollama-cloud/kimi-k3",
                kind: .thinking,
                configID: "effort",
                valueRaw: "high"
            ),
            openCodeDiscoveryKey: nil
        )
        await flushParameterMutation(session, on: viewModel)
        let emptyAfterNilKey = await AgentSessionActor.run { session.acpModelParameterSelections.isEmpty }
        XCTAssertTrue(emptyAfterNilKey)

        let mismatchedKey = OpenCodeACPModelParameterKey(
            workspacePath: "/other-workspace",
            modelRaw: "ollama-cloud/kimi-k3"
        )
        viewModel.selectACPModelParameter(
            ACPModelParameterSelection(
                providerID: .openCode,
                baseModelRaw: "ollama-cloud/kimi-k3",
                kind: .thinking,
                configID: "effort",
                valueRaw: "high"
            ),
            openCodeDiscoveryKey: mismatchedKey
        )
        await flushParameterMutation(session, on: viewModel)
        let emptyAfterMismatch = await AgentSessionActor.run { session.acpModelParameterSelections.isEmpty }
        XCTAssertTrue(emptyAfterMismatch)
    }

    /// A held `.available` observation with a legitimately NIL-workspace key renders, matching
    /// the setter's whole-key comparison (a successfully resolved nil-workspace key is valid).
    func testOpenCodeNilWorkspaceKeyObservationStillRenders() async {
        let viewModel = await makeViewModel(workspacePath: nil)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")
        installOpenCodeObservation(viewModel, workspacePath: nil)

        XCTAssertFalse(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty)
    }

    /// Regression: the projection must not collapse "authority resolution failed" (no key)
    /// into "resolved nil-workspace key" via optional chaining. A broken worktree binding makes
    /// `effectiveWorkspacePath` throw, so the held available NIL-workspace observation must NOT
    /// render — the setter would reject the click by whole-key comparison, so rendering would
    /// show a control that is displayed but not clickable.
    func testOpenCodeNilWorkspaceObservationIsWithheldWhenWorkspaceResolutionFails() async {
        let viewModel = await makeViewModel(workspacePath: nil)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        let session = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")
        installOpenCodeObservation(viewModel, workspacePath: nil)
        XCTAssertFalse(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty)

        // With no workspace fallback the session binds to its single worktree; a garbage root
        // makes the binding's validated execution root unresolvable, which throws.
        let garbage = "/definitely/not/a/real/root-\(UUID().uuidString)"
        await AgentSessionActor.run {
            session.worktreeBindings = [
                AgentSessionWorktreeBinding(
                    id: "binding",
                    repositoryID: "repo",
                    repoKey: "repo-key",
                    logicalRootPath: garbage,
                    logicalRootName: "fixture",
                    worktreeID: "worktree",
                    worktreeRootPath: garbage,
                    source: "test"
                )
            ]
        }
        await syncSessionSnapshot(session, on: viewModel)

        XCTAssertNil(viewModel.openCodeParameterDiscoveryKey(session: session, modelRaw: "ollama-cloud/kimi-k3"))
        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty)
    }

    func testOneChoiceOpenCodeObservationRendersSingleMenuOption() async {
        let workspacePath = "/workspace-a"
        let viewModel = await makeViewModel(workspacePath: workspacePath)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")
        installOpenCodeObservation(
            viewModel,
            workspacePath: workspacePath,
            choices: [.init(rawValue: "max", displayName: "Max")],
            currentValueRaw: "max"
        )

        let controls = viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls
        XCTAssertEqual(controls.count, 1)
        XCTAssertEqual(controls.first?.choices.map(\.displayName), ["Max"])
        XCTAssertEqual(controls.first?.selectedDisplayName, "Max")
    }

    func testOpenCodeLoadingObservationOmitsControlsButKeepsSubmissionUsable() async {
        let workspacePath = "/workspace-a"
        let viewModel = await makeViewModel(workspacePath: workspacePath)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")
        viewModel.test_setOpenCodeModelParameterObservation(
            OpenCodeACPModelParameterSnapshot(
                key: OpenCodeACPModelParameterKey(workspacePath: workspacePath, modelRaw: "ollama-cloud/kimi-k3"),
                state: .loading,
                updatedAt: Date()
            )
        )

        let props = viewModel.makeComposerProps(tabID: tabID)
        XCTAssertTrue(props.acpModelParameterControls.isEmpty)
        XCTAssertNotNil(props.submitTarget)
    }

    func testStaleProviderParameterSelectionIsRejected() async {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        let session = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .cursor, modelRaw: "grok-4.6")

        viewModel.selectACPModelParameter(
            ACPModelParameterSelection(
                providerID: .openCode,
                baseModelRaw: "grok-4.6",
                kind: .thinking,
                configID: "effort",
                valueRaw: "high"
            )
        )
        await flushParameterMutation(session, on: viewModel)

        let selectionsEmpty = await AgentSessionActor.run { session.acpModelParameterSelections.isEmpty }
        XCTAssertTrue(selectionsEmpty)
    }

    func testOpenCodeSavedIntentSurvivesAbsentCachedMetadataForLiveValidation() {
        let saved = ACPModelParameterSelection(
            providerID: .openCode,
            baseModelRaw: "ollama-cloud/kimi-k3",
            kind: .thinking,
            configID: "effort",
            valueRaw: "max"
        )

        // No observation -> no parameter set authority (demand-scoped, not the registry), but
        // the stored selection still round-trips through effectiveSelections unchanged.
        XCTAssertNil(
            ACPModelParameterResolver.parameterSet(
                providerID: .openCode,
                selectedModelRaw: "ollama-cloud/kimi-k3"
            )
        )
        XCTAssertEqual(
            ACPModelParameterResolver.effectiveSelections(
                providerID: .openCode,
                selectedModelRaw: "ollama-cloud/kimi-k3",
                persistedSelections: [saved]
            ),
            [saved]
        )
    }

    func testActiveOpenCodeRunLocksParameterControls() async {
        let workspacePath = "/workspace-a"
        let viewModel = await makeViewModel(workspacePath: workspacePath)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        let session = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")
        installOpenCodeObservation(viewModel, workspacePath: workspacePath)
        await AgentSessionActor.run { session.runState = .running }
        await applySessionToBindings(session, on: viewModel)

        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).areModelControlsDisabled)
        let discoveryKey = viewModel.makeComposerProps(tabID: tabID)
            .acpModelParameterControls.first?.openCodeDiscoveryKey
        viewModel.selectACPModelParameter(
            ACPModelParameterSelection(
                providerID: .openCode,
                baseModelRaw: "ollama-cloud/kimi-k3",
                kind: .thinking,
                configID: "effort",
                valueRaw: "high"
            ),
            openCodeDiscoveryKey: discoveryKey
        )
        await flushParameterMutation(session, on: viewModel)
        let selectionsEmpty = await AgentSessionActor.run { session.acpModelParameterSelections.isEmpty }
        XCTAssertTrue(selectionsEmpty)
    }

    func testActiveOpenCodeRunWithoutParameterMetadataDoesNotLockModelControls() async {
        let viewModel = await makeViewModel(workspacePath: "/workspace-a")
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }

        _ = await makeInstalledSession(
            on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "anthropic/claude-sonnet", runState: .running
        )

        XCTAssertFalse(viewModel.makeComposerProps(tabID: tabID).areModelControlsDisabled)
    }

    func testUnknownCursorModelHasNoControls() {
        XCTAssertTrue(ACPModelParameterResolver.resolve(
            providerID: .cursor,
            selectedModelRaw: "future-cursor-model",
            persistedSelections: []
        ).isEmpty)
    }

    // MARK: - Demand-scoped observation lifecycle (injected stream)

    /// Explicit per-subscription handles for the injected stream provider. Each resync gets
    /// its OWN `AsyncStream` and continuation; the test records each registration (its
    /// bounded barrier) at PROVIDER-CALL time (before the VM awaits the stream), then yields
    /// onto that specific subscription, so a foreign/late delivery reaches the view model —
    /// there is no replay/ordering/routing hub to filter it out first.
    private actor SubscriptionRecorder {
        struct Registration {
            let id: UUID
            let key: OpenCodeACPModelParameterKey
        }

        private var registrations: [Registration] = []
        private var continuations: [UUID: AsyncStream<OpenCodeACPModelParameterSnapshot>.Continuation] = [:]

        /// Called by the injected stream provider. Registration happens synchronously on this
        /// actor (before the returned stream is handed back), so a subsequent
        /// `waitForSubscription` reliably observes it even if the VM has not started consuming.
        func register(workspace: String?, model: String) -> (AsyncStream<OpenCodeACPModelParameterSnapshot>, UUID) {
            let key = OpenCodeACPModelParameterKey(workspacePath: workspace, modelRaw: model)
            let (stream, continuation) = AsyncStream<OpenCodeACPModelParameterSnapshot>.makeStream(
                bufferingPolicy: .bufferingNewest(4)
            )
            let id = UUID()
            registrations.append(Registration(id: id, key: key))
            continuations[id] = continuation
            return (stream, id)
        }

        /// Bounded registration barrier: returns the ID of the NEWEST subscription for `model`
        /// that appeared after `baseline` (a value captured before the resync), so concurrent
        /// stale and current subscriptions are disambiguated.
        func waitForSubscription(model: String, seconds: UInt64, after baseline: Int = 0) async throws -> UUID {
            struct RegistrationTimeout: Error {}
            let deadline = Date().addingTimeInterval(TimeInterval(seconds))
            let canonical = ACPModelParameterIdentity.canonicalBaseModelRaw(model, providerID: .openCode)
            while true {
                if let match = registrations[baseline...].last(where: { $0.key.canonicalBaseModelRaw == canonical }) {
                    return match.id
                }
                if Date() >= deadline {
                    throw RegistrationTimeout()
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        func registrationCount() -> Int {
            registrations.count
        }

        func continuation(for id: UUID) -> AsyncStream<OpenCodeACPModelParameterSnapshot>.Continuation? {
            continuations[id]
        }

        /// Adapts the injected provider signature: registers and returns the stream.
        func stream(workspace: String?, model: String) -> AsyncStream<OpenCodeACPModelParameterSnapshot> {
            let (stream, _) = register(workspace: workspace, model: model)
            return stream
        }
    }

    /// Drives the composer's demand-scoped observation through the INJECTED stream (not the
    /// direct setter), so target capture, key matching, and acceptance gating are all exercised
    /// the way production wiring does. This is the [P2-e] regression: the captured workspace
    /// string is un-normalized (`/a/child/..`) while the observation's key is normalized, and the
    /// control must still render.
    @MainActor
    func testComposerObservationThroughInjectedStreamAcceptsNormalizedKeyEquivalence() async throws {
        AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .openCode)
        defer { AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .openCode) }
        // `/workspace-root/child/..` and `/workspace-root` are the same logical directory.
        let rawWorkspacePath = "/workspace-root/child/.."
        let recorder = SubscriptionRecorder()
        let viewModel = AgentModeViewModel(
            testWorkspacePath: rawWorkspacePath,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Picker-only tests must not start a Codex session")
            },
            testUsesProductionAgentDefaultsAndModelPolling: true,
            testOpenCodeModelParameterStreamProvider: { [recorder] workspace, model in
                await recorder.stream(workspace: workspace, model: model)
            }
        )
        let tabID = UUID()
        await viewModel.test_ensureRuntimeBootstrapped()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }
        defer { viewModel.stopOpenCodeModelsSubscription() }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .cursor, modelRaw: "grok-4.6")
        // Drive the production resync path: switching the agent through the VM's public mutable
        // state fires the didSet hook that subscribes to the injected stream. (The direct-setter
        // picker tests bypass this subscription entirely; the lifecycle tests must not.)
        let baseline = await recorder.registrationCount()
        viewModel.selectedAgent = .openCode
        // The test availability context lacks the demand-scoped catalog model, so the VM's didSet
        // normalizes to the resolved OpenCode default; model the observation on that resolved
        // model so the acceptance gate's key match is exercised (not bypassed).
        let effectiveModelRaw = viewModel.selectedModelRaw

        // No controls render before any observation arrives.
        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty)
        XCTAssertNil(viewModel.openCodeModelParameterObservation)

        // Deliver a normalized-key observation onto the registered subscription only after the
        // resync has registered it; bounded so a broken acceptance gate fails fast.
        let subscriptionID = try await recorder.waitForSubscription(model: effectiveModelRaw, seconds: 5, after: baseline)
        let observation = openCodeEffortObservation(
            workspacePath: "/workspace-root",
            modelRaw: effectiveModelRaw
        )
        await recorder.continuation(for: subscriptionID)?.yield(observation)
        try await eventually(seconds: 5) {
            !viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty
        }

        // The HELD observation (not just the rendered controls) carries the normalized key.
        XCTAssertEqual(
            viewModel.openCodeModelParameterObservation?.key.workspacePath,
            "/workspace-root"
        )
        let controls = viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls
        XCTAssertEqual(controls.count, 1)
        XCTAssertEqual(controls.first?.configID, "effort")
        XCTAssertEqual(controls.first?.openCodeDiscoveryKey?.workspacePath, "/workspace-root")
    }

    func testComposerReconcilesRestoredModelWithoutResubscribingUnchangedTarget() async throws {
        AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .openCode)
        defer { AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .openCode) }
        let workspacePath = "/workspace-a"
        let recorder = SubscriptionRecorder()
        let viewModel = AgentModeViewModel(
            testWorkspacePath: workspacePath,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Picker-only tests must not start a Codex session")
            },
            testUsesProductionAgentDefaultsAndModelPolling: true,
            testOpenCodeModelParameterStreamProvider: { workspace, model in
                await recorder.stream(workspace: workspace, model: model)
            }
        )
        let tabID = UUID()
        await viewModel.test_ensureRuntimeBootstrapped()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }
        defer { viewModel.stopOpenCodeModelsSubscription() }
        let session = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .openCode, modelRaw: "ollama-cloud/kimi-k3")
        let firstModelRaw = await AgentSessionActor.run { session.selectedModelRaw }
        let firstSubscription = try await recorder.waitForSubscription(model: firstModelRaw, seconds: 5)
        let firstObservation = openCodeEffortObservation(workspacePath: workspacePath)
        await recorder.continuation(for: firstSubscription)?.yield(firstObservation)
        try await eventually(seconds: 5) { viewModel.openCodeModelParameterObservation == firstObservation }

        // Hydration applies under isRestoringState, bypassing the model property's didSet.
        await AgentSessionActor.run { session.selectedModelRaw = "anthropic/claude-sonnet" }
        await applySessionToBindings(session, on: viewModel)
        XCTAssertNil(viewModel.openCodeModelParameterObservation)
        XCTAssertTrue(viewModel.ui.composer.props.acpModelParameterControls.isEmpty)
        let secondModelRaw = await AgentSessionActor.run { session.selectedModelRaw }
        let secondSubscription = try await recorder.waitForSubscription(model: secondModelRaw, seconds: 5)
        let secondObservation = openCodeEffortObservation(workspacePath: workspacePath, modelRaw: secondModelRaw)
        await recorder.continuation(for: secondSubscription)?.yield(secondObservation)
        try await eventually(seconds: 5) { viewModel.openCodeModelParameterObservation == secondObservation }

        // Reapplying bindings, canonical-equivalent spelling, and ordinary UI publications
        // must retain both the held result and its subscription (no extra ACP acquisition).
        await AgentSessionActor.run { session.selectedModelRaw = " ANTHROPIC/CLAUDE-SONNET " }
        await applySessionToBindings(session, on: viewModel)
        await applySessionToBindings(session, on: viewModel)
        viewModel.syncComposerUIState()
        XCTAssertEqual(viewModel.openCodeModelParameterObservation, secondObservation)
        XCTAssertEqual(viewModel.makeComposerProps().acpModelParameterControls.first?.selectedDisplayName, "Low")
        let registrations = await recorder.registrationCount()
        XCTAssertEqual(registrations, 2)

        // A late previous-target delivery cannot replace the restored target's controls.
        await recorder.continuation(for: firstSubscription)?.yield(firstObservation)
        let currentModelRaw = await AgentSessionActor.run { session.selectedModelRaw }
        await recorder.continuation(for: secondSubscription)?.yield(
            openCodeEffortObservation(workspacePath: workspacePath, modelRaw: currentModelRaw, currentValueRaw: "high")
        )
        try await eventually(seconds: 5) {
            viewModel.makeComposerProps().acpModelParameterControls.first?.selectedDisplayName == "High"
        }
        XCTAssertEqual(viewModel.openCodeModelParameterObservation?.key, secondObservation.key)
    }

    /// A wrong-key snapshot arriving on the CURRENT subscription is rejected by the view
    /// model's acceptance gate — the held observation stays nil and no controls render — and
    /// the same live subscription still renders its own valid result afterward. There is no
    /// fixture filtering: the foreign snapshot is yielded directly onto the recorded
    /// continuation, so the rejection proven here is the view model's own, not the fixture's.
    @MainActor
    func testComposerObservationRejectsForeignKeyOnCurrentSubscription() async throws {
        // Two valid OpenCode models so the target switch is a real (accepted) change.
        let modelA = "ollama-cloud/kimi-k3"
        let modelB = "anthropic/claude-sonnet"
        AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .openCode)
        defer { AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .openCode) }
        _ = AgentModelCatalogRuntime.shared.acpRegistry.updateDiscoveredModels(
            ACPDiscoveredSessionModels(
                options: [
                    .init(rawValue: modelA, displayName: "Kimi K3", description: nil, isPlaceholderDefault: false, isProviderDefault: true),
                    .init(rawValue: modelB, displayName: "Claude Sonnet", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
                ],
                currentModelRaw: modelA,
                modelParameterSets: []
            ),
            for: .openCode
        )

        let workspacePath = "/workspace-a"
        let recorder = SubscriptionRecorder()
        let viewModel = AgentModeViewModel(
            testWorkspacePath: workspacePath,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Picker-only tests must not start a Codex session")
            },
            testUsesProductionAgentDefaultsAndModelPolling: true,
            testOpenCodeModelParameterStreamProvider: { [recorder] workspace, model in
                await recorder.stream(workspace: workspace, model: model)
            }
        )
        let tabID = UUID()
        await viewModel.test_ensureRuntimeBootstrapped()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }
        defer { viewModel.stopOpenCodeModelsSubscription() }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .cursor, modelRaw: "grok-4.6")
        viewModel.selectedAgent = .openCode
        viewModel.selectedModelRaw = modelA

        // Establish model A's controls via its registered subscription.
        let subscriptionA = try await recorder.waitForSubscription(model: modelA, seconds: 5)
        await recorder.continuation(for: subscriptionA)?.yield(
            openCodeEffortObservation(workspacePath: workspacePath, modelRaw: modelA)
        )
        try await eventually(seconds: 5) {
            viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty == false
        }
        XCTAssertNotNil(viewModel.openCodeModelParameterObservation)

        // Switch the composer target to model B; the resync synchronously clears the
        // observation and B has no metadata yet, so controls are empty.
        let baseline = await recorder.registrationCount()
        viewModel.selectModel(rawModel: modelB)
        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty)
        XCTAssertNil(viewModel.openCodeModelParameterObservation)

        // Push a FOREIGN snapshot (model A's key) directly onto the CURRENT (B) subscription.
        // It reaches the view model unfiltered, whose captured target is B, so the gate must
        // reject it: no controls and no held observation change.
        let subscriptionB = try await recorder.waitForSubscription(model: modelB, seconds: 5, after: baseline)
        await recorder.continuation(for: subscriptionB)?.yield(
            openCodeEffortObservation(workspacePath: workspacePath, modelRaw: modelA)
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty)
        XCTAssertNil(viewModel.openCodeModelParameterObservation)

        // The same current subscription still receives and renders B's own valid result —
        // one foreign delivery never killed it.
        await recorder.continuation(for: subscriptionB)?.yield(
            openCodeEffortObservation(workspacePath: workspacePath, modelRaw: modelB)
        )
        try await eventually(seconds: 5) {
            !viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty
        }
        XCTAssertEqual(
            viewModel.openCodeModelParameterObservation?.key.canonicalBaseModelRaw,
            modelB
        )
    }

    /// Switching the provider away from OpenCode cancels the observation: the controls drop,
    /// the held observation clears, and the composer stays submittable. Asserts only that
    /// clearing and termination.
    @MainActor
    func testComposerObservationCancellationClearsOnProviderSwitch() async throws {
        AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .openCode)
        defer { AgentModelCatalogRuntime.shared.acpRegistry.test_reset(providerID: .openCode) }
        let workspacePath = "/workspace-a"
        let recorder = SubscriptionRecorder()
        let viewModel = AgentModeViewModel(
            testWorkspacePath: workspacePath,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Picker-only tests must not start a Codex session")
            },
            testUsesProductionAgentDefaultsAndModelPolling: true,
            testOpenCodeModelParameterStreamProvider: { [recorder] workspace, model in
                await recorder.stream(workspace: workspace, model: model)
            }
        )
        let tabID = UUID()
        await viewModel.test_ensureRuntimeBootstrapped()
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer { viewModel.test_setCurrentTabIDOverride(nil) }
        defer { viewModel.stopOpenCodeModelsSubscription() }

        _ = await makeInstalledSession(on: viewModel, tabID: tabID, agent: .cursor, modelRaw: "grok-4.6")
        let baseline = await recorder.registrationCount()
        viewModel.selectedAgent = .openCode
        let effectiveModelRaw = viewModel.selectedModelRaw

        let subscriptionID = try await recorder.waitForSubscription(model: effectiveModelRaw, seconds: 5, after: baseline)
        await recorder.continuation(for: subscriptionID)?.yield(
            openCodeEffortObservation(workspacePath: workspacePath, modelRaw: effectiveModelRaw)
        )
        try await eventually(seconds: 5) {
            viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty == false
        }

        // Switch provider away from OpenCode: the observation is cancelled and controls drop,
        // while submission stays usable.
        viewModel.selectedAgent = .cursor
        try await eventually(seconds: 5) {
            viewModel.makeComposerProps(tabID: tabID).acpModelParameterControls.isEmpty
        }
        XCTAssertNotNil(viewModel.makeComposerProps(tabID: tabID).submitTarget)
        XCTAssertNil(viewModel.openCodeModelParameterObservation)
    }

    /// Bounded polling barrier: fails the test with a useful message if `condition` never
    /// becomes true, instead of parking the runner forever.
    @MainActor
    private func eventually(
        seconds: UInt64,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        struct ConditionTimeout: Error {}
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        while Date() < deadline {
            if condition() {
                return
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        if condition() {
            return
        }
        XCTFail("Timed out after \(seconds)s waiting for composer observation condition.")
        throw ConditionTimeout()
    }

    private func makeViewModel(workspacePath: String? = nil) async -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            testWorkspacePath: workspacePath,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Picker-only tests must not start a Codex session")
            }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        return viewModel
    }

    private func makeInstalledSession(
        on viewModel: AgentModeViewModel,
        tabID: UUID,
        agent: AgentProviderKind,
        modelRaw: String,
        runState: AgentSessionRunState = .idle,
        applyBindings: Bool = true
    ) async -> AgentModeViewModel.TabSession {
        let session = await AgentSessionActor.run {
            let session = AgentModeViewModel.TabSession(tabID: tabID)
            session.hasLoadedPersistedState = true
            session.selectedAgent = agent
            session.selectedModelRaw = modelRaw
            session.runState = runState
            return session
        }
        await viewModel.test_installLiveSession(session)
        if applyBindings {
            await applySessionToBindings(session, on: viewModel)
        }
        return session
    }

    private func syncSessionSnapshot(
        _ session: AgentModeViewModel.TabSession,
        on viewModel: AgentModeViewModel
    ) async {
        let snapshot = await AgentSessionActor.run {
            let host = viewModel.test_runtimeHost
            host.w25_refreshSnapshotCache(for: session)
            return host.w25_tabSessionSnapshotSync(forTabID: session.tabID)
        }
        if let snapshot {
            viewModel.w25_applyTabSessionSnapshot(snapshot)
        }
    }

    private func applySessionToBindings(
        _ session: AgentModeViewModel.TabSession,
        on viewModel: AgentModeViewModel
    ) async {
        await syncSessionSnapshot(session, on: viewModel)
        let snapshot = await viewModel.runtimeHost.w25PrepareApplySessionToBindings(
            session: session,
            currentTabID: viewModel.currentTabID,
            allowHeadlessFallback: viewModel.allowsHeadlessActiveTranscriptBindingPublication,
            currentPresentationTabID: viewModel.activeTranscriptPresentation.tabID,
            hasWorkspaceManager: viewModel.workspaceManager != nil,
            activeSessionIDForTab: viewModel.w25TabID(for: session).flatMap {
                viewModel.workspaceManager?.activeAgentSessionID(forTabID: $0)
            },
            revision: viewModel.activeTranscriptPresentation.revision,
            restorationStore: viewModel.transcriptRestoration
        )
        viewModel.w25ApplyBindingsSnapshot(snapshot)
    }

    private func updateBindingsFromSession(
        _ session: AgentModeViewModel.TabSession,
        on viewModel: AgentModeViewModel
    ) async {
        await syncSessionSnapshot(session, on: viewModel)
        guard let tabID = viewModel.w25TabID(for: session), tabID == viewModel.currentTabID else { return }
        let snapshot = await viewModel.runtimeHost.w25PrepareUpdateBindingsSnapshot(
            session: session,
            rebuildsTranscript: true,
            currentTabID: tabID,
            allowHeadlessFallback: viewModel.allowsHeadlessActiveTranscriptBindingPublication,
            currentPresentationTabID: viewModel.activeTranscriptPresentation.tabID,
            hasWorkspaceManager: viewModel.workspaceManager != nil,
            activeSessionIDForTab: viewModel.workspaceManager?.activeAgentSessionID(forTabID: tabID),
            revision: viewModel.activeTranscriptPresentation.revision,
            restorationStore: viewModel.transcriptRestoration,
            includeDebugSummary: false
        )
        viewModel.w25ApplyBindingsSnapshot(snapshot)
    }

    private func flushParameterMutation(
        _ session: AgentModeViewModel.TabSession,
        on viewModel: AgentModeViewModel
    ) async {
        await viewModel.modelSelectionTask?.value
        await syncSessionSnapshot(session, on: viewModel)
        await Task.yield()
    }

    /// OpenCode effort metadata is demand-scoped, so picker tests install a scripted observation
    /// directly into the view model (never the provider-global registry, which is no longer the
    /// OpenCode parameter authority).
    private func openCodeEffortObservation(
        workspacePath: String?,
        modelRaw: String = "ollama-cloud/kimi-k3",
        choices: [ACPModelParameterChoice] = [
            .init(rawValue: "low", displayName: "Low"),
            .init(rawValue: "high", displayName: "High")
        ],
        currentValueRaw: String = "low"
    ) -> OpenCodeACPModelParameterSnapshot {
        OpenCodeACPModelParameterSnapshot(
            key: OpenCodeACPModelParameterKey(workspacePath: workspacePath, modelRaw: modelRaw),
            state: .available(
                ACPModelParameterSet(
                    baseModelRaw: modelRaw,
                    parameters: [
                        .init(
                            kind: .thinking,
                            configID: "effort",
                            displayName: "Effort",
                            choices: choices,
                            currentValueRaw: currentValueRaw
                        )
                    ]
                )
            ),
            updatedAt: Date()
        )
    }

    private func installOpenCodeObservation(
        _ viewModel: AgentModeViewModel,
        workspacePath: String?,
        modelRaw: String = "ollama-cloud/kimi-k3",
        choices: [ACPModelParameterChoice]? = nil,
        currentValueRaw: String = "low"
    ) {
        viewModel.test_setOpenCodeModelParameterObservation(
            openCodeEffortObservation(
                workspacePath: workspacePath,
                modelRaw: modelRaw,
                choices: choices ?? [
                    .init(rawValue: "low", displayName: "Low"),
                    .init(rawValue: "high", displayName: "High")
                ],
                currentValueRaw: currentValueRaw
            )
        )
    }

    private func cursorEffortSelection(valueRaw: String) -> ACPModelParameterSelection {
        ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .thinking,
            configID: "effort",
            valueRaw: valueRaw
        )
    }

    private func cursorSpeedSelection(valueRaw: String) -> ACPModelParameterSelection {
        ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .speed,
            configID: "fast",
            valueRaw: valueRaw
        )
    }
}
