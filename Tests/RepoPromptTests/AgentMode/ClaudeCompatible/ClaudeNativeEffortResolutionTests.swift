import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptSettingsCore
import XCTest

final class ClaudeNativeEffortResolutionTests: XCTestCase {
    private actor FixedModelResolver: ClaudeCodeLaunchEnvironmentResolving {
        func resolve(
            variant _: ClaudeCodeRuntimeVariant,
            requestedModel _: String?
        ) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
            ClaudeCompatiblePluginLaunchEnvironment(
                effectiveModel: "claude-opus-5-5",
                environmentOverrides: [:],
                backendID: nil
            )
        }
    }

    private actor EffortRequests {
        var levels: [String] = []
        func record(_ level: String?) {
            if let level {
                levels.append(level)
            }
        }
    }

    @MainActor
    private func withClaudeDefaults(_ body: () async throws -> Void) async rethrows {
        let defaults = UserDefaults.standard
        let keys = ["claudeCodeEffortLevel", "claudeCodeEffortLevelsByModelSlug"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.removeObject(forKey: keys[1])
        ClaudeAgentToolPreferences.setEffortLevel(.high)
        try await body()
    }

    @MainActor
    private func effortViewModel(windowID: Int = 1) async -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            testWindowID: windowID,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Effort selection tests must not start Codex")
            },
            claudeControllerFactory: { _, _, _, _ in
                preconditionFailure("Effort selection tests must not start Claude")
            },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "effort selection test") },
            mcpServerEnabler: { false }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        return viewModel
    }

    @MainActor
    private func refreshPermissionBindingState(
        in viewModel: AgentModeViewModel,
        from session: AgentTabSession,
        syncUI: Bool = false
    ) async {
        let snapshot = await viewModel.runtimeHost.w25BuildBindingsSnapshot(
            for: session,
            revision: viewModel.activeTranscriptPresentation.revision,
            restorationStore: viewModel.transcriptRestoration
        )
        viewModel.ui.statusPills.cacheBindingsSnapshot(snapshot)
        _ = viewModel.updatePermissionBindingState(from: snapshot, syncUI: syncUI)
    }

    @MainActor
    private func activeEffortSession(in viewModel: AgentModeViewModel) async -> (tabID: UUID, session: AgentTabSession) {
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = await viewModel.session(for: tabID)
        await AgentSessionActor.run {
            session.selectedModelRaw = "claude-opus-5-5"
        }
        if let tabSnapshot = await viewModel.runtimeHost.w25_tabSessionSnapshot(forTabID: tabID) {
            viewModel.w25_applyTabSessionSnapshot(tabSnapshot)
        }
        viewModel.updateBindingsFromSession(session)
        await refreshPermissionBindingState(in: viewModel, from: session, syncUI: false)
        return (tabID, session)
    }

    @MainActor
    func testAntigravitySecurePermissionNotificationRefreshesBothWindows() async throws {
        let first = await effortViewModel()
        let second = await effortViewModel(windowID: 2)
        first.test_setupObservers()
        second.test_setupObservers()
        let (secureStore, firstRevision, secondRevision) = try await AgentSessionActor.run {
            let firstPreferences = first.test_runtimeHost.providerBindingService.preferences
            let secondPreferences = second.test_runtimeHost.providerBindingService.preferences
            let secureStore = try XCTUnwrap(firstPreferences.securePermissions)
            XCTAssertTrue(secondPreferences.securePermissions === secureStore)
            return (
                secureStore,
                firstPreferences.revision(for: .antigravity),
                secondPreferences.revision(for: .antigravity)
            )
        }

        NotificationCenter.default.post(
            name: .agentPermissionSecureStoreDidChange, object: secureStore,
            userInfo: [AgentPermissionSecureStoreNotificationKey.domain: AgentPermissionSecureDomain.antigravity.rawValue]
        )
        try await AsyncTestWait.waitUntil("antigravity secure permission notification refreshes both windows") {
            await AgentSessionActor.run {
                first.test_runtimeHost.providerBindingService.preferences.revision(for: .antigravity) == firstRevision + 1
                    && second.test_runtimeHost.providerBindingService.preferences.revision(for: .antigravity) == secondRevision + 1
            }
        }
        let (updatedFirstRevision, updatedSecondRevision) = await AgentSessionActor.run {
            (
                first.test_runtimeHost.providerBindingService.preferences.revision(for: .antigravity),
                second.test_runtimeHost.providerBindingService.preferences.revision(for: .antigravity)
            )
        }
        XCTAssertEqual(updatedFirstRevision, firstRevision + 1)
        XCTAssertEqual(updatedSecondRevision, secondRevision + 1)
    }

    @MainActor
    func testClaudeEffortChangeKeepsOtherWindowSessionAndControlsUnchanged() async throws {
        try await withClaudeDefaults {
            let first = await effortViewModel()
            let second = await effortViewModel(windowID: 2)
            let (_, firstSession) = await activeEffortSession(in: first)
            let (secondTabID, secondSession) = await activeEffortSession(in: second)
            addTeardownBlock {
                await AgentSessionActor.run {
                    firstSession.saveDebounceTask?.cancel()
                    secondSession.saveDebounceTask?.cancel()
                }
            }
            let initialSecondEffort = await AgentSessionActor.run {
                second.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: secondSession)
            }
            XCTAssertEqual(initialSecondEffort, .high)
            let settings = AgentProviderPermissionsSettingsViewModel(
                bindingService: second.providerBindingService,
                claudeEffortLevelProvider: { second.composerSessionSnapshot(for: secondTabID)?.claudeEffortLevel }
            )
            XCTAssertEqual(settings.controlsBinding(for: .claude)?.claudeTools?.effortLevel, .high)

            first.setClaudeEffortLevel(.low)
            try await AsyncTestWait.waitUntil("first window Claude effort change applied") {
                let applied = await AgentSessionActor.run { firstSession.persistedReasoningEffortRaw == "low" }
                return applied && first.activeProviderControlsBinding?.claudeTools?.effortLevel == .low
            }
            await refreshPermissionBindingState(in: second, from: secondSession, syncUI: false)

            let (firstPersisted, secondPersisted, secondEffort) = await AgentSessionActor.run {
                (
                    firstSession.persistedReasoningEffortRaw,
                    secondSession.persistedReasoningEffortRaw,
                    second.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: secondSession)
                )
            }
            XCTAssertEqual(firstPersisted, "low")
            XCTAssertEqual(secondPersisted, "high")
            XCTAssertEqual(first.activeProviderControlsBinding?.claudeTools?.effortLevel, .low)
            XCTAssertEqual(second.activeProviderControlsBinding?.claudeTools?.effortLevel, .high)
            XCTAssertEqual(settings.controlsBinding(for: .claude)?.claudeTools?.effortLevel, .high)
            XCTAssertEqual(secondEffort, .high)
            XCTAssertEqual(ClaudeAgentToolPreferences.effortLevel(
                forModelRaw: "claude-opus-5-5", agentKind: .claudeCode
            ), .low)
        }
    }

    @MainActor
    func testNewClaudeSessionUsesLastUsedDefaultWithoutChangingExistingSession() async throws {
        try await withClaudeDefaults {
            let first = await effortViewModel()
            let second = await effortViewModel(windowID: 2)
            let (_, existing) = await activeEffortSession(in: first)
            let (_, edited) = await activeEffortSession(in: second)
            addTeardownBlock {
                await AgentSessionActor.run {
                    existing.saveDebounceTask?.cancel()
                    edited.saveDebounceTask?.cancel()
                }
            }
            second.setClaudeEffortLevel(.low)
            try await AsyncTestWait.waitUntil("second window Claude effort default updated") {
                await AgentSessionActor.run { edited.persistedReasoningEffortRaw == "low" }
            }

            let newSession = await first.session(for: UUID())
            addTeardownBlock {
                await AgentSessionActor.run { newSession.saveDebounceTask?.cancel() }
            }
            let (newEffort, existingEffort) = await AgentSessionActor.run {
                (
                    first.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: newSession),
                    first.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: existing)
                )
            }
            XCTAssertEqual(newEffort, .low)
            XCTAssertEqual(existingEffort, .high)
        }
    }

    @MainActor
    func testNewClaudeSessionPreservesExplicitEncodedEffortOverLastUsedDefault() async {
        await withClaudeDefaults {
            let viewModel = await effortViewModel()
            // The picker only accepts a model while a chat is open.
            let currentTabID = UUID()
            viewModel.test_setCurrentTabIDOverride(currentTabID)
            let current = await viewModel.session(for: currentTabID)
            viewModel.selectModel(rawModel: "claude-opus-5-5:low")
            // The new chat opens straight away, without waiting for the pick to reach the current one.
            let session = await viewModel.session(for: UUID())
            await viewModel.modelSelectionTask?.value
            addTeardownBlock {
                await AgentSessionActor.run {
                    current.saveDebounceTask?.cancel()
                    session.saveDebounceTask?.cancel()
                }
            }

            let (effort, persistedRaw, selectedModelRaw) = await AgentSessionActor.run {
                (
                    viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: session),
                    session.persistedReasoningEffortRaw,
                    session.selectedModelRaw
                )
            }
            XCTAssertEqual(effort, .low)
            XCTAssertEqual(persistedRaw, "low")
            XCTAssertEqual(ClaudeAgentToolPreferences.effortLevel(
                forModelRaw: selectedModelRaw, agentKind: .claudeCode
            ), .high)
        }
    }

    @MainActor
    func testRestoredClaudeEffortSurvivesChangedDefaultsAndEncodedModel() async throws {
        try await withClaudeDefaults {
            let persisted = AgentSession(
                name: "Saved effort", agentKind: AgentProviderKind.claudeCode.rawValue,
                agentModel: "claude-opus-5-5:high", agentReasoningEffort: "low"
            )
            let decoded = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(persisted))
            let viewModel = await effortViewModel()
            let (tabID, session) = await activeEffortSession(in: viewModel)
            addTeardownBlock {
                await AgentSessionActor.run { session.saveDebounceTask?.cancel() }
            }
            let decodedModel = try XCTUnwrap(decoded.agentModel)
            await AgentSessionActor.run {
                session.selectedModelRaw = decodedModel
                viewModel.test_runtimeHost.w25_restoreClaudeEffort(from: decoded, tabID: tabID)
            }
            await refreshPermissionBindingState(in: viewModel, from: session, syncUI: false)

            let (persistedRaw, effort) = await AgentSessionActor.run {
                (
                    session.persistedReasoningEffortRaw,
                    viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: session)
                )
            }
            XCTAssertEqual(persistedRaw, "low")
            XCTAssertEqual(effort, .low)
            XCTAssertEqual(viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel, .low)
        }
    }

    @MainActor
    func testLegacyClaudeSessionAdoptsDefaultOnceAndPersistsIt() async throws {
        try await withClaudeDefaults {
            let legacy = AgentSession(name: "Legacy effort", agentKind: AgentProviderKind.claudeCode.rawValue)
            let viewModel = await effortViewModel()
            let (tabID, session) = await activeEffortSession(in: viewModel)
            addTeardownBlock {
                await AgentSessionActor.run { session.saveDebounceTask?.cancel() }
            }
            let (initialPersisted, selectedModelRaw) = await AgentSessionActor.run {
                viewModel.test_runtimeHost.w25_restoreClaudeEffort(from: legacy, tabID: tabID)
                return (session.persistedReasoningEffortRaw, session.selectedModelRaw)
            }
            XCTAssertEqual(initialPersisted, "high")

            ClaudeAgentToolPreferences.setEffortLevel(.low, forModelRaw: selectedModelRaw, agentKind: .claudeCode)
            let effortAfterDefaultChange = await AgentSessionActor.run {
                viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: session)
            }
            XCTAssertEqual(effortAfterDefaultChange, .high)
            let adoptedRaw = await AgentSessionActor.run { session.persistedReasoningEffortRaw }
            let saved = AgentSession(name: "Adopted effort", agentReasoningEffort: adoptedRaw)
            let restored = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(saved))
            let effortAfterRestore = await AgentSessionActor.run {
                viewModel.test_runtimeHost.w25_restoreClaudeEffort(from: restored, tabID: tabID)
                return viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: session)
            }
            XCTAssertEqual(effortAfterRestore, .high)
        }
    }

    @MainActor
    func testClaudePickerOverridesEncodedEffortInBothControlsAndExecutionResolver() async throws {
        try await withClaudeDefaults {
            let viewModel = await effortViewModel()
            let (_, session) = await activeEffortSession(in: viewModel)
            addTeardownBlock {
                await AgentSessionActor.run { session.saveDebounceTask?.cancel() }
            }
            viewModel.selectModel(rawModel: "claude-opus-5-5:high")
            try await AsyncTestWait.waitUntil("encoded Claude model selected") {
                await AgentSessionActor.run { session.selectedModelRaw == "claude-opus-5-5:high" }
            }
            viewModel.setClaudeEffortLevel(.low)
            try await AsyncTestWait.waitUntil("Claude effort picker applied low") {
                let effort = await AgentSessionActor.run {
                    viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: session)
                }
                return effort == .low && viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel == .low
            }
            let lowEffort = await AgentSessionActor.run {
                viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: session)
            }
            XCTAssertEqual(lowEffort, .low)
            XCTAssertEqual(viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel, .low)

            viewModel.selectModel(rawModel: "claude-opus-5-5:high")
            try await AsyncTestWait.waitUntil("re-selecting encoded Claude model restored high") {
                let effort = await AgentSessionActor.run {
                    viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: session)
                }
                return effort == .high && viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel == .high
            }
            let highEffort = await AgentSessionActor.run {
                viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: session)
            }
            XCTAssertEqual(highEffort, .high)
            XCTAssertEqual(viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel, .high)
        }
    }

    @AgentSessionActor
    func testNativeConfigurationUsesSessionEffortRatherThanSharedOrEncodedEffort() async {
        let requests = EffortRequests()
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(), tabID: UUID(), windowID: 1, workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: FixedModelResolver()
        )
        await controller.test_installConfigurationTransport(controlRequest: { request in
            await requests.record((request["settings"] as? [String: Any])?["effortLevel"] as? String)
            return [:]
        }, write: { _ in })
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1, workspacePathProvider: { _ in nil },
            claudeControllerFactory: { _, _, _, _ in controller }
        )
        let session = AgentTabSession(tabID: UUID())
        session.selectedModelRaw = "claude-opus-5-5:high"
        session.selectedClaudeEffortRaw = "low"
        session.claudeController = controller

        await coordinator.applyCurrentClaudeModelAndEffortIfPossible(for: session, reason: "test.session-effort")
        let levels = await requests.levels
        XCTAssertEqual(levels, ["low"])
    }

    func testTurnScopedEffortOverridesEncodedModelEffortInFlagSettings() async throws {
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: UUID(),
            tabID: UUID(),
            windowID: 1,
            workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false", runtimeVariant: .standard),
            environmentResolver: FixedModelResolver()
        )

        let overridden = try await controller.test_resolveApplyFlagSettingsRequest(
            model: "claude-opus-5-5:high",
            effortLevel: .low
        )
        XCTAssertEqual((overridden?["settings"] as? [String: Any])?["effortLevel"] as? String, "low")

        let baseline = try await controller.test_resolveApplyFlagSettingsRequest(
            model: "claude-opus-5-5:high",
            effortLevel: nil
        )
        XCTAssertEqual((baseline?["settings"] as? [String: Any])?["effortLevel"] as? String, "high")
    }

    @AgentSessionActor
    func testMCPExplicitClaudeEffortPinWinsOverStoredPreference() async {
        let extracted = AgentExternalMCPRunStarter.extractReasoningEffort(from: "claude-opus-5-5:low")
        XCTAssertEqual(extracted.model, "claude-opus-5-5:low")
        XCTAssertEqual(extracted.effort, "low")
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: extracted.effort,
            isMCPOriginated: true,
            stored: .high
        ), .low)
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: extracted.effort,
            isMCPOriginated: false,
            stored: .high
        ), .low)
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5",
            agentKind: .claudeCode,
            pinnedEffortRaw: nil,
            isMCPOriginated: true,
            stored: .high
        ), .high)
        XCTAssertEqual(ClaudeAgentModeCoordinator.validatedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: "low",
            isMCPOriginated: true
        ), .low)
        XCTAssertNil(ClaudeAgentModeCoordinator.validatedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5",
            agentKind: .claudeCode,
            pinnedEffortRaw: "low",
            isMCPOriginated: false
        ))
    }

    @AgentSessionActor
    func testEncodedManualEffortIsBaselineButValidMCPPinStillWins() async {
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: "high",
            isMCPOriginated: false,
            stored: .high
        ), .low)
        XCTAssertEqual(ClaudeAgentModeCoordinator.resolvedMCPPinnedEffort(
            modelRaw: "claude-opus-5-5:low",
            agentKind: .claudeCode,
            pinnedEffortRaw: "high",
            isMCPOriginated: true,
            stored: .medium
        ), .high)
    }

    @MainActor
    func testColdClaudeControlsDoNotSaveBeforeHydrationAndAdoptionPreservesContent() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rpce-claude-cold-effort-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        defer {
            WindowStatesManager.shared.unregisterWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let workspace = window.workspaceManager.createWorkspace(
            name: "Cold Claude effort", repoPaths: [root.path], ephemeral: true
        )
        await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "coldClaudeEffortTests")
        let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace, syncPromptText: true)
        let tabID = try XCTUnwrap(activeWorkspace.activeComposeTabID)
        let viewModel = window.agentModeViewModel
        await viewModel.test_ensureRuntimeBootstrapped()
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.selectedModelRaw = "claude-opus-5-5"
        }
        let sessionID = UUID()
        let installedBinding = await viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(installedBinding)
        viewModel.test_setCurrentTabIDOverride(tabID)
        addTeardownBlock {
            await MainActor.run { viewModel.test_setCurrentTabIDOverride(nil) }
            await AgentSessionActor.run { session.saveDebounceTask?.cancel() }
        }
        let permitsBeforeHydration = await AgentSessionActor.run {
            session.saveDebounceTask?.cancel()
            session.hasLoadedPersistedState = false
            session.selectedClaudeEffortRaw = nil
            session.isDirty = false
            return session.permitsBoundOperationAndSave
        }
        XCTAssertFalse(permitsBeforeHydration, "An existing cold conversation has no restoration proof yet")
        var saves: [AgentSession] = []
        let saver: AgentModeViewModel.AgentSessionSaver = { saved, _, _ in
            saves.append(saved)
            return root.appendingPathComponent("session.json")
        }
        viewModel.test_setAgentSessionSaver(saver)
        await viewModel.test_syncWorkspaceInputsToRuntime()
        await viewModel.runtimeHost.w25_setPersistenceSaver { saved, workspace, count in
            try await saver(saved, workspace, count)
        }
        let (coldEffort, expected) = await AgentSessionActor.run {
            (
                viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: session),
                viewModel.test_runtimeHost.providerBindingService.claudeEffortLevel(
                    forModelRaw: session.selectedModelRaw, agentKind: session.selectedAgent
                )
            )
        }
        let settings = AgentProviderPermissionsSettingsViewModel(
            bindingService: viewModel.providerBindingService,
            claudeEffortLevelProvider: { coldEffort }
        )
        XCTAssertEqual(settings.controlsBinding(for: .claude)?.claudeTools?.effortLevel, expected)
        await Task { @AgentSessionActor in
            await viewModel.test_persistence.flushSave(for: tabID)
        }.value
        XCTAssertTrue(saves.isEmpty, "Projecting cold controls must not persist an incomplete existing conversation")
        let effortBeforeHydration = await AgentSessionActor.run { session.selectedClaudeEffortRaw }
        XCTAssertNil(effortBeforeHydration, "Default adoption waits for authoritative hydration")

        // Commit the authoritative payload before restoring the legacy effort, as hydration does.
        try await Task { @AgentSessionActor in
            session.setItemsSilently([.user("Existing conversation")], reason: .persistedSessionHydration)
            session.providerSessionID = "existing-provider-session"
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.hasLoadedPersistedState = true
            _ = try XCTUnwrap(
                session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
                "Only the applied conversation payload may permit the legacy-effort migration save."
            )
            viewModel.test_runtimeHost.w25_restoreClaudeEffort(
                from: AgentSession(id: sessionID, name: "Legacy conversation"),
                tabID: tabID
            )
            await viewModel.test_persistence.flushSave(for: tabID)
        }.value
        XCTAssertEqual(saves.count, 1)
        let saved = try XCTUnwrap(saves.last)
        XCTAssertEqual(saved.id, sessionID)
        XCTAssertEqual(saved.agentReasoningEffort, expected.rawValue)
        XCTAssertEqual(saved.providerSessionID, "existing-provider-session")
        XCTAssertEqual(saved.toLiveItems().map(\.text), ["Existing conversation"])
    }

    @MainActor
    func testMCPConfigurationPreservesClaudePinAndClearsItForUnpinnedModel() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rpce-claude-effort-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        defer {
            WindowStatesManager.shared.unregisterWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        await window.workspaceManager.awaitInitialized()
        let workspace = window.workspaceManager.createWorkspace(
            name: "Claude MCP effort pin",
            repoPaths: [root.path],
            ephemeral: true
        )
        await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "claudeEffortPinTests")
        let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace, syncPromptText: true)
        let tabID = try XCTUnwrap(activeWorkspace.activeComposeTabID)
        let workspaceIndex = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == activeWorkspace.id })
        window.workspaceManager.workspaces[workspaceIndex].customStoragePath = root.appendingPathComponent("sessions", isDirectory: true)
        let sessionID = UUID()
        let persisted = AgentSession(
            id: sessionID, workspaceID: activeWorkspace.id, composeTabID: tabID,
            name: "Claude effort pin", agentKind: AgentProviderKind.claudeCode.rawValue,
            agentModel: "claude-opus-5-5", isMCPOriginated: true
        )
        let savedFile = try await AgentSessionDataService.shared.saveAgentSession(
            persisted, for: window.workspaceManager.workspaces[workspaceIndex]
        )
        let viewModel = window.agentModeViewModel
        await viewModel.test_ensureRuntimeBootstrapped()
        let pending = await viewModel.session(for: tabID)
        let installedPendingBinding = await viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: pending, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(installedPendingBinding)
        await AgentSessionActor.run {
            pending.hasLoadedPersistedState = false
        }
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        try await AgentSessionActor.run {
            _ = try XCTUnwrap(
                session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
                "MCP configuration requires the existing conversation to be restored."
            )
            XCTAssertTrue(session.isMCPOriginated)
        }
        viewModel.test_setCurrentTabIDOverride(UUID())
        addTeardownBlock {
            await MainActor.run { viewModel.test_setCurrentTabIDOverride(nil) }
            await AgentSessionActor.run {
                for session in viewModel.test_sessions.values {
                    session.saveDebounceTask?.cancel()
                }
            }
        }
        let saver: AgentModeViewModel.AgentSessionSaver = { saved, workspace, count in
            try await AgentSessionDataService.shared.saveAgentSession(
                saved, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript,
                trustedCanonicalItemCount: count
            )
        }
        viewModel.test_setAgentSessionSaver(saver)
        await viewModel.test_syncWorkspaceInputsToRuntime()
        await viewModel.runtimeHost.w25_setPersistenceSaver { saved, workspace, count in
            try await saver(saved, workspace, count)
        }

        try await viewModel.mcpConfigureSession(
            tabID: tabID,
            agentRaw: AgentProviderKind.claudeCode.rawValue,
            modelRaw: "claude-opus-5-5",
            reasoningEffortRaw: "low"
        )
        await Task { @AgentSessionActor in
            XCTAssertEqual(session.selectedReasoningEffortRaw, "low")
            XCTAssertEqual(session.persistedReasoningEffortRaw, "low")
            session.isDirty = true
            await viewModel.test_persistence.flushSave(for: tabID)
        }.value
        let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: savedFile))
        XCTAssertEqual(saved.agentReasoningEffort, "low")
        try await AsyncTestWait.waitUntil("session index reflects saved Claude effort") {
            viewModel.ownerValidatedSessionIndex[sessionID]?.agentReasoningEffortRaw == "low"
        }
        XCTAssertEqual(viewModel.ownerValidatedSessionIndex[sessionID]?.agentReasoningEffortRaw, "low")

        viewModel.test_removeSession(tabID: tabID)
        await viewModel.runtimeHost.w25_removeSession(tabID: tabID)
        let restored = await viewModel.session(for: tabID)
        let restoredPersistedEffort = await AgentSessionActor.run { restored.persistedReasoningEffortRaw }
        XCTAssertEqual(restoredPersistedEffort, "low")
        let hydrated = await viewModel.ensureSessionReady(tabID: tabID)
        XCTAssertTrue(hydrated === restored)
        try await AgentSessionActor.run {
            _ = try XCTUnwrap(
                restored.permitsBoundOperationAndSave ? restored.currentRestorationBindingToken : nil,
                "Reconfiguring the reopened conversation requires its saved payload."
            )
            viewModel.test_runtimeHost.w25_restoreClaudeEffort(from: saved, tabID: tabID)
            XCTAssertEqual(viewModel.test_runtimeHost.claudeCoordinator.currentClaudeEffortLevel(for: restored), .low)
        }

        try await viewModel.mcpConfigureSession(
            tabID: tabID,
            agentRaw: AgentProviderKind.claudeCode.rawValue,
            modelRaw: "claude-opus-5-5",
            reasoningEffortRaw: nil
        )
        let clearedEffort = await AgentSessionActor.run { restored.selectedReasoningEffortRaw }
        XCTAssertNil(clearedEffort)
    }
}
