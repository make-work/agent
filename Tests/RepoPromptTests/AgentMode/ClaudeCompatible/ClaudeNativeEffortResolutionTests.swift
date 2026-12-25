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
    private func withClaudeDefaults(_ body: () throws -> Void) rethrows {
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
        try body()
    }

    @MainActor
    private func effortViewModel(windowID: Int = 1) -> AgentModeViewModel {
        AgentModeViewModel(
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
    }

    @MainActor
    private func activeEffortSession(in viewModel: AgentModeViewModel) -> AgentTabSession {
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedModelRaw = "claude-opus-5-5"
        viewModel.updateBindingsFromSession(session)
        return session
    }

    @MainActor
    func testAntigravitySecurePermissionNotificationRefreshesBothWindows() async throws {
        let first = effortViewModel()
        let second = effortViewModel(windowID: 2)
        first.test_setupObservers()
        second.test_setupObservers()
        let firstPreferences = first.providerBindingService.preferences
        let secondPreferences = second.providerBindingService.preferences
        let secureStore = try XCTUnwrap(firstPreferences.securePermissions)
        XCTAssertTrue(secondPreferences.securePermissions === secureStore)
        let firstRevision = firstPreferences.revision(for: .antigravity)
        let secondRevision = secondPreferences.revision(for: .antigravity)

        NotificationCenter.default.post(
            name: .agentPermissionSecureStoreDidChange, object: secureStore,
            userInfo: [AgentPermissionSecureStoreNotificationKey.domain: AgentPermissionSecureDomain.antigravity.rawValue]
        )
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        XCTAssertEqual(firstPreferences.revision(for: .antigravity), firstRevision + 1)
        XCTAssertEqual(secondPreferences.revision(for: .antigravity), secondRevision + 1)
    }

    @MainActor
    func testClaudeEffortChangeKeepsOtherWindowSessionAndControlsUnchanged() {
        withClaudeDefaults {
            let first = effortViewModel()
            let second = effortViewModel(windowID: 2)
            let firstSession = activeEffortSession(in: first)
            let secondSession = activeEffortSession(in: second)
            defer {
                firstSession.saveDebounceTask?.cancel()
                secondSession.saveDebounceTask?.cancel()
            }
            XCTAssertEqual(second.claudeCoordinator.currentClaudeEffortLevel(for: secondSession), .high)
            let settings = AgentProviderPermissionsSettingsViewModel(
                bindingService: second.providerBindingService,
                claudeEffortLevelProvider: { second.claudeCoordinator.currentClaudeEffortLevel(for: secondSession) }
            )
            XCTAssertEqual(settings.controlsBinding(for: .claude)?.claudeTools?.effortLevel, .high)

            first.setClaudeEffortLevel(.low)
            second.updatePermissionBindingState(from: secondSession, syncUI: false)

            XCTAssertEqual(firstSession.persistedReasoningEffortRaw, "low")
            XCTAssertEqual(secondSession.persistedReasoningEffortRaw, "high")
            XCTAssertEqual(first.activeProviderControlsBinding?.claudeTools?.effortLevel, .low)
            XCTAssertEqual(second.activeProviderControlsBinding?.claudeTools?.effortLevel, .high)
            XCTAssertEqual(settings.controlsBinding(for: .claude)?.claudeTools?.effortLevel, .high)
            XCTAssertEqual(second.claudeCoordinator.currentClaudeEffortLevel(for: secondSession), .high)
            XCTAssertEqual(ClaudeAgentToolPreferences.effortLevel(
                forModelRaw: "claude-opus-5-5", agentKind: .claudeCode
            ), .low)
        }
    }

    @MainActor
    func testNewClaudeSessionUsesLastUsedDefaultWithoutChangingExistingSession() {
        withClaudeDefaults {
            let first = effortViewModel()
            let second = effortViewModel(windowID: 2)
            let existing = activeEffortSession(in: first)
            let edited = activeEffortSession(in: second)
            defer {
                existing.saveDebounceTask?.cancel()
                edited.saveDebounceTask?.cancel()
            }
            second.setClaudeEffortLevel(.low)

            let newSession = first.session(for: UUID())
            defer { newSession.saveDebounceTask?.cancel() }
            XCTAssertEqual(first.claudeCoordinator.currentClaudeEffortLevel(for: newSession), .low)
            XCTAssertEqual(first.claudeCoordinator.currentClaudeEffortLevel(for: existing), .high)
        }
    }

    @MainActor
    func testNewClaudeSessionPreservesExplicitEncodedEffortOverLastUsedDefault() {
        withClaudeDefaults {
            let viewModel = effortViewModel()
            viewModel.selectedAgent = .claudeCode
            viewModel.selectModel(rawModel: "claude-opus-5-5:low")
            let session = viewModel.session(for: UUID())
            defer { session.saveDebounceTask?.cancel() }

            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .low)
            XCTAssertEqual(session.persistedReasoningEffortRaw, "low")
            XCTAssertEqual(ClaudeAgentToolPreferences.effortLevel(
                forModelRaw: session.selectedModelRaw, agentKind: .claudeCode
            ), .high)
        }
    }

    @MainActor
    func testRestoredClaudeEffortSurvivesChangedDefaultsAndEncodedModel() throws {
        try withClaudeDefaults {
            let persisted = AgentSession(
                name: "Saved effort", agentKind: AgentProviderKind.claudeCode.rawValue,
                agentModel: "claude-opus-5-5:high", agentReasoningEffort: "low"
            )
            let decoded = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(persisted))
            let viewModel = effortViewModel()
            let session = activeEffortSession(in: viewModel)
            defer { session.saveDebounceTask?.cancel() }
            session.selectedModelRaw = try XCTUnwrap(decoded.agentModel)
            viewModel.restoreClaudeEffort(from: decoded, to: session)
            viewModel.updatePermissionBindingState(from: session, syncUI: false)

            XCTAssertEqual(session.persistedReasoningEffortRaw, "low")
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .low)
            XCTAssertEqual(viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel, .low)
        }
    }

    @MainActor
    func testLegacyClaudeSessionAdoptsDefaultOnceAndPersistsIt() throws {
        try withClaudeDefaults {
            let legacy = AgentSession(name: "Legacy effort", agentKind: AgentProviderKind.claudeCode.rawValue)
            let viewModel = effortViewModel()
            let session = activeEffortSession(in: viewModel)
            defer { session.saveDebounceTask?.cancel() }
            viewModel.restoreClaudeEffort(from: legacy, to: session)
            XCTAssertEqual(session.persistedReasoningEffortRaw, "high")

            ClaudeAgentToolPreferences.setEffortLevel(.low, forModelRaw: session.selectedModelRaw, agentKind: .claudeCode)
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .high)
            let saved = AgentSession(name: "Adopted effort", agentReasoningEffort: session.persistedReasoningEffortRaw)
            let restored = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(saved))
            viewModel.restoreClaudeEffort(from: restored, to: session)
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .high)
        }
    }

    @MainActor
    func testClaudePickerOverridesEncodedEffortInBothControlsAndExecutionResolver() {
        withClaudeDefaults {
            let viewModel = effortViewModel()
            let session = activeEffortSession(in: viewModel)
            defer { session.saveDebounceTask?.cancel() }
            viewModel.selectModel(rawModel: "claude-opus-5-5:high")
            viewModel.setClaudeEffortLevel(.low)
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .low)
            XCTAssertEqual(viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel, .low)

            viewModel.selectModel(rawModel: "claude-opus-5-5:high")
            XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session), .high)
            XCTAssertEqual(viewModel.activeProviderControlsBinding?.claudeTools?.effortLevel, .high)
        }
    }

    @MainActor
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

    @MainActor
    func testMCPExplicitClaudeEffortPinWinsOverStoredPreference() {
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

    @MainActor
    func testEncodedManualEffortIsBaselineButValidMCPPinStillWins() {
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
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = "claude-opus-5-5"
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ))
        viewModel.test_setCurrentTabIDOverride(tabID)
        defer {
            viewModel.test_setCurrentTabIDOverride(nil)
            session.saveDebounceTask?.cancel()
        }
        session.saveDebounceTask?.cancel()
        session.hasLoadedPersistedState = false
        session.selectedClaudeEffortRaw = nil
        session.isDirty = false
        XCTAssertFalse(session.permitsBoundOperationAndSave, "An existing cold conversation has no restoration proof yet")
        var saves: [AgentSession] = []
        viewModel.test_setAgentSessionSaver { saved, _, _ in
            saves.append(saved)
            return root.appendingPathComponent("session.json")
        }
        let settings = AgentProviderPermissionsSettingsViewModel(
            bindingService: viewModel.providerBindingService,
            claudeEffortLevelProvider: { viewModel.claudeCoordinator.currentClaudeEffortLevel(for: session) }
        )
        let expected = viewModel.providerBindingService.claudeEffortLevel(
            forModelRaw: session.selectedModelRaw, agentKind: session.selectedAgent
        )
        XCTAssertEqual(settings.controlsBinding(for: .claude)?.claudeTools?.effortLevel, expected)
        await viewModel.persistenceRuntime.flushSave(for: tabID)
        XCTAssertTrue(saves.isEmpty, "Projecting cold controls must not persist an incomplete existing conversation")
        XCTAssertNil(session.selectedClaudeEffortRaw, "Default adoption waits for authoritative hydration")

        // Commit the authoritative payload before restoring the legacy effort, as hydration does.
        session.setItemsSilently([.user("Existing conversation")], reason: .persistedSessionHydration)
        session.providerSessionID = "existing-provider-session"
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "Only the applied conversation payload may permit the legacy-effort migration save."
        )
        viewModel.restoreClaudeEffort(from: AgentSession(id: sessionID, name: "Legacy conversation"), to: session)
        await viewModel.persistenceRuntime.flushSave(for: tabID)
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
        let pending = viewModel.session(for: tabID)
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: pending, updateWorkspaceMetadata: true
        ))
        pending.hasLoadedPersistedState = false
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "MCP configuration requires the existing conversation to be restored."
        )
        XCTAssertTrue(session.isMCPOriginated)
        viewModel.test_setCurrentTabIDOverride(UUID())
        defer {
            viewModel.test_setCurrentTabIDOverride(nil)
            for session in viewModel.sessions.values {
                session.saveDebounceTask?.cancel()
            }
        }
        viewModel.test_setAgentSessionSaver { saved, workspace, count in
            try await AgentSessionDataService.shared.saveAgentSession(
                saved, for: workspace, preparation: .alreadyCanonicalTranscript,
                trustedCanonicalItemCount: count
            )
        }

        try await viewModel.mcpConfigureSession(
            tabID: tabID,
            agentRaw: AgentProviderKind.claudeCode.rawValue,
            modelRaw: "claude-opus-5-5",
            reasoningEffortRaw: "low"
        )
        XCTAssertEqual(session.selectedReasoningEffortRaw, "low")
        XCTAssertEqual(session.persistedReasoningEffortRaw, "low")
        session.isDirty = true
        await viewModel.persistenceRuntime.flushSave(for: tabID)
        let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: savedFile))
        XCTAssertEqual(saved.agentReasoningEffort, "low")
        XCTAssertEqual(viewModel.ownerValidatedSessionIndex[sessionID]?.agentReasoningEffortRaw, "low")

        viewModel.test_removeSession(tabID: tabID)
        let restored = viewModel.session(for: tabID)
        XCTAssertEqual(restored.persistedReasoningEffortRaw, "low")
        let hydrated = await viewModel.ensureSessionReady(tabID: tabID)
        XCTAssertTrue(hydrated === restored)
        _ = try XCTUnwrap(
            restored.permitsBoundOperationAndSave ? restored.currentRestorationBindingToken : nil,
            "Reconfiguring the reopened conversation requires its saved payload."
        )
        viewModel.restoreClaudeEffort(from: saved, to: restored)
        XCTAssertEqual(viewModel.claudeCoordinator.currentClaudeEffortLevel(for: restored), .low)

        try await viewModel.mcpConfigureSession(
            tabID: tabID,
            agentRaw: AgentProviderKind.claudeCode.rawValue,
            modelRaw: "claude-opus-5-5",
            reasoningEffortRaw: nil
        )
        XCTAssertNil(restored.selectedReasoningEffortRaw)
    }
}
