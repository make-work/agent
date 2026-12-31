import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptPersistence
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Live-view-model regressions for the cross-session send transaction.
///
/// The reducer, envelope, and bridge suites cover the transaction's *inputs*; this suite covers the
/// ordering and non-consumption guarantees that only exist once a real `AgentModeViewModel`, a real
/// composer claim, and real persistence are in play. Everything here uses a non-Codex agent on
/// purpose: the Codex path reports its own send outcome, while Claude/ACP/headless historically
/// reported success and pre-start failure identically.
@AgentSessionActor
final class AgentSessionLinkSendTransactionLiveTests: XCTestCase {
    // MARK: - Configuration-only model transaction

    private func advertiseModel(_ raw: String = "test-native:high", agent: AgentProviderKind = .claudeCode) -> String {
        AgentModelCatalogRuntime.shared.record([
            AgentModelOption(
                rawValue: raw,
                displayName: "Test model",
                description: nil,
                isPlaceholderDefault: false,
                isProviderDefault: false
            )
        ], for: agent, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: agent))
        return AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: raw).rawValue
    }

    private func setModel(
        _ fixture: Fixture, modelID: String,
        liveness: @escaping AgentSessionLinkSendLivenessProbe = {
            .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
        },
        fence: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
    ) async -> AgentSessionLinkModelOutcome {
        await fixture.viewModel.test_linkExecution.agentSessionLinkPerformSetModel(
            to: fixture.candidate, modelID: modelID, liveness: liveness,
            availability: { .init() }, reauthorize: fence
        )
    }

    func testRoleModelSelectionUsesRealTransactionAndCannotChangeProviderOrReviveLease() async throws {
        for crossProvider in [false, true] {
            for revoked in [false, true] {
                let fixture = try await makeFixture()
                defer { fixture.session.saveDebounceTask?.cancel() }
                let agent: AgentProviderKind = crossProvider ? .codexExec : .claudeCode
                _ = advertiseModel("test-native:high", agent: agent)
                defer { AgentModelCatalogRuntime.shared.invalidate(agent) }
                let before = fixture.session.selectedModelRaw
                let generation = fixture.session.saveRequestGeneration
                let result = await fixture.viewModel.test_linkExecution.agentSessionLinkPerformSetModel(
                    to: fixture.candidate, modelID: "explore",
                    liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                    availability: { .init() },
                    roleSelectionProvider: { _, _ in .init(agent: agent, modelRaw: "test-native:high") },
                    reauthorize: { revoked ? .managementRevoked : .committed }
                )
                if crossProvider {
                    guard case let .refused(code, message, _) = result else { return XCTFail("Cross-provider role must refuse") }
                    XCTAssertEqual(code, "model_agent_mismatch")
                    XCTAssertTrue(message.contains("pass its exact model_id: codexExec:test-native:high"), message)
                    XCTAssertTrue(message.contains("same-agent"))
                } else if revoked {
                    guard case .blocked(.managementRevoked) = result else { return XCTFail("Original revoked lease must refuse") }
                } else {
                    guard case let .accepted(receipt) = result else { return XCTFail("Role must use real model commit") }
                    XCTAssertEqual(receipt.modelID, "claudeCode:test-native:high")
                    continue
                }
                XCTAssertEqual(fixture.session.selectedModelRaw, before)
                XCTAssertEqual(fixture.session.saveRequestGeneration, generation)
                XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            }
        }
    }

    func testModelRefusalOffersOnlyBoundedAdvertisedSameAgentAlternatives() async throws {
        let fixture = try await makeFixture()
        let catalog = AgentModelCatalogRuntime.shared
        defer { catalog.invalidate(.claudeCode) }
        let options = (0 ..< 20).map { index in
            AgentModelOption(
                rawValue: "alternative-\(index)",
                displayName: "Alternative",
                description: nil,
                isPlaceholderDefault: false,
                isProviderDefault: false
            )
        }
        catalog.record(options, for: .claudeCode, generation: catalog.productionGeneration(for: .claudeCode))
        let before = fixture.session.selectedModelRaw
        let outcome = await setModel(fixture, modelID: "claudeCode:not-advertised")
        guard case let .refused(code, _, alternatives) = outcome else { return XCTFail("Expected catalog refusal") }
        XCTAssertEqual(code, "model_not_advertised")
        XCTAssertEqual(alternatives.count, 8)
        for id in alternatives {
            XCTAssertTrue(id.hasPrefix("claudeCode:"))
            XCTAssertNoThrow(try catalog.selection(id, availability: .init()))
        }
        XCTAssertEqual(fixture.session.selectedModelRaw, before)
    }

    func testSetModelChangesOnlyNextTurnConfigurationAndPreservesStagedHandoff() async throws {
        let fixture = try await makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel()
            AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        }
        let modelID = advertiseModel()
        fixture.session.pendingHandoff = AgentModeViewModel.PendingHandoffState(
            payload: "staged handoff", createdAt: Date(timeIntervalSince1970: 10), sourceItemID: UUID(),
            defersProviderLockUntilSend: true, isStagedForSend: true
        )
        fixture.session.acpModelParameterSelections = [.init(
            providerID: .openCode, baseModelRaw: "vendor/old", kind: .thinking,
            configID: "effort", valueRaw: "high"
        )]
        fixture.session.codexConversationID = "preserved-thread"
        fixture.session.providerSessionID = "preserved-native"
        fixture.session.draftText = "local draft"
        let handoff = fixture.session.pendingHandoff
        let pins = fixture.session.acpModelParameterSelections
        let binding = fixture.session.persistentSessionBindingIdentity
        let saveGeneration = fixture.session.saveRequestGeneration
        let globals = UserDefaults.standard.dictionaryRepresentation() as NSDictionary
        guard case let .accepted(receipt) = await setModel(fixture, modelID: modelID) else {
            return XCTFail("Expected configuration acceptance")
        }
        XCTAssertTrue(receipt.changed)
        XCTAssertEqual(receipt.modelID, modelID)
        XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
        XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, "high")
        let expectedModel = fixture.session.selectedModelRaw
        try await AsyncTestWait.waitUntil("view model synced selected model") {
            await MainActor.run {
                fixture.viewModel.selectedModelRaw == expectedModel
                    && fixture.viewModel.ui.composer.props.selectedModelRaw == expectedModel
                    && fixture.viewModel.ui.composer.props.selectedReasoningEffortDisplayName == "High"
            }
        }
        let (vmSelectedModel, composerSelectedModel, effortDisplayName, isRestoringState) = await MainActor.run {
            (
                fixture.viewModel.selectedModelRaw,
                fixture.viewModel.ui.composer.props.selectedModelRaw,
                fixture.viewModel.ui.composer.props.selectedReasoningEffortDisplayName,
                fixture.viewModel.isRestoringState
            )
        }
        XCTAssertEqual(vmSelectedModel, fixture.session.selectedModelRaw)
        XCTAssertEqual(composerSelectedModel, fixture.session.selectedModelRaw)
        XCTAssertEqual(effortDisplayName, "High")
        XCTAssertFalse(isRestoringState)
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        XCTAssertEqual(fixture.session.acpModelParameterSelections, pins)
        XCTAssertEqual(fixture.session.persistentSessionBindingIdentity, binding)
        XCTAssertEqual(fixture.session.codexConversationID, "preserved-thread")
        XCTAssertEqual(fixture.session.providerSessionID, "preserved-native")
        XCTAssertEqual(fixture.session.draftText, "local draft")
        XCTAssertEqual(UserDefaults.standard.dictionaryRepresentation() as NSDictionary, globals)
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertNil(fixture.session.runID)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        XCTAssertEqual(fixture.session.saveRequestGeneration, saveGeneration + 1)
        XCTAssertFalse(fixture.events.contains(.save), "Only schedule persistence; never flush inside set_model")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        guard case let .accepted(noop) = await setModel(fixture, modelID: modelID) else { return XCTFail("Expected no-op") }
        XCTAssertFalse(noop.changed)
        XCTAssertEqual(fixture.session.saveRequestGeneration, saveGeneration + 1)
    }

    func testModelTabIndexTracksNestedEditsReplacementAmbiguityAndActiveWorkspace() async throws {
        let fixture = try await makeFixture()
        let manager = fixture.manager
        let workspaceID = fixture.candidate.workspaceID
        let tabID = fixture.candidate.tabID
        let sessionID = fixture.candidate.sessionID
        try await MainActor.run {
            let original = try XCTUnwrap(manager.activeWorkspace)
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)?.activeAgentSessionID, sessionID)
            manager.workspaces[0].composeTabs.insert(ComposeTabState(id: UUID(), name: "Before"), at: 0)
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)?.activeAgentSessionID, sessionID)
            manager.workspaces[0].composeTabs.removeLast()
            XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID))
            manager.workspaces = [original]
            manager.workspaces[0].composeTabs.append(original.composeTabs[0])
            XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID), "Duplicate tabs are not last-wins")
            manager.workspaces = [original, original]
            XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID), "Duplicate workspaces are not last-wins")
            manager.workspaces = [original]
            XCTAssertNotNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID))
            manager.activeWorkspace = nil
            XCTAssertNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID), "An indexed inactive workspace is not a live model endpoint")
            manager.activeWorkspace = original
            XCTAssertNotNil(manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID))
        }
    }

    func testModelCandidatesUseConfigurationFreeProviderLabels() async throws {
        let fixture = try await makeFixture()
        for agent: AgentProviderKind in [.claudeCodeGLM, .kimiCode, .customClaudeCompatible] {
            fixture.session.selectedAgent = agent
            let candidate = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkModelCandidate(for: fixture.candidate.domainEndpoint))
            XCTAssertEqual(candidate.providerDisplayName, agent.rawValue, "Model admission must not load a compatible backend's configured display name")
            XCTAssertNil(candidate.locationLabel)
            XCTAssertEqual(candidate.domainEndpoint, fixture.candidate.domainEndpoint)
        }
    }

    func testSetModelRefusesUnavailableOtherAgentWithoutTouchingTheSession() async throws {
        let catalog = AgentModelCatalogRuntime.shared
        for (modelID, code) in [
            ("devin:default", "model_agent_unavailable"), ("codexExec:not-advertised", "model_not_advertised")
        ] {
            let fixture = try await makeFixture()
            seedSwitchSource(fixture)
            catalog.invalidate(.devin)
            _ = advertiseModel(agent: .codexExec)
            defer { catalog.invalidate(.codexExec) }
            let before = SwitchState(fixture)
            var fences = 0
            let result = await setModel(fixture, modelID: modelID, fence: {
                fences += 1
                return .committed
            })
            guard case let .refused(actual, _, _) = result else { return XCTFail("\(modelID): \(result)") }
            XCTAssertEqual(actual, code)
            XCTAssertEqual(fences, 0)
            XCTAssertEqual(SwitchState(fixture), before)
            XCTAssertFalse(fixture.events.contains(.save))
        }
    }

    // MARK: - Automatic provider switch

    /// What a refused switch must leave exactly as it was.
    private struct SwitchState: Equatable {
        let agent: AgentProviderKind
        let model: String
        let effort: String?
        let profile: AgentProviderPermissionProfile
        let providerID: String?
        let codexID: String?
        let handoff: AgentPendingHandoffState
        let items: [UUID]
        let isClaimed: Bool

        @AgentSessionActor
        init(_ fixture: Fixture) {
            let session = fixture.session
            agent = session.selectedAgent
            model = session.selectedModelRaw
            effort = session.selectedReasoningEffortRaw
            profile = session.permissionProfile
            providerID = session.providerSessionID
            codexID = session.codexConversationID
            handoff = session.pendingHandoff
            items = session.items.map(\.id)
            isClaimed = session.activeComposerSubmitAttempt != nil
                || fixture.viewModel.test_handoff.providerSwitchMutation != nil
        }
    }

    private func seedSwitchSource(
        _ fixture: Fixture, agent: AgentProviderKind = .claudeCode, turns: [(String, String)] = [("Fix the build", "Fixed it")]
    ) {
        let session = fixture.session
        session.selectedAgent = agent
        // Developer defaults must not decide whether a switch is allowed.
        session.permissionProfile = .mcpSafeDefaults
        session.providerSessionID = "source-thread"
        session.codexConversationID = agent == .codexExec ? "source-codex-thread" : nil
        for (request, reply) in turns {
            session.appendItem(.user(request, sequenceIndex: session.nextSequenceIndex))
            session.appendItem(.assistant(reply, sequenceIndex: session.nextSequenceIndex))
        }
    }

    /// Any catalog read republishes Claude's real list, so a made-up Claude model would vanish mid-switch.
    private func advertisedClaudeModel() throws -> String {
        let options = AgentModelCatalog.options(for: .claudeCode, availability: .init())
        let option = try XCTUnwrap(options.first { $0.rawValue.hasSuffix(":high") })
        return AgentModelSelectionID(agentRaw: AgentProviderKind.claudeCode.rawValue, modelRaw: option.rawValue).rawValue
    }

    private func switchCode(_ outcome: AgentSessionLinkModelOutcome) -> String? {
        if case let .switchRefused(code, _, _) = outcome { return code }
        return nil
    }

    func testMapModelWriterRefusesChangedEffortAndBusyAfterAuthorization() async throws {
        for busy in [true, false] {
            let fixture = try await makeFixture()
            let session = fixture.session
            seedSwitchSource(fixture, agent: .codexExec)
            let modelID = advertiseModel("test-native-high", agent: .codexExec)
            defer {
                session.saveDebounceTask?.cancel()
                AgentModelCatalogRuntime.shared.invalidate(.codexExec)
            }
            let before = session.selectedModelRaw
            let generation = session.controlGeneration
            var reachedFence = false
            let result = await setModel(fixture, modelID: modelID, liveness: {
                AgentsMapDirectSendRouting.modelLiveness(session, switching: false, isCurrent: session.controlGeneration == generation)
            }, fence: {
                reachedFence = true
                if busy {
                    session.runState = .waitingForUser
                } else {
                    let effort = session.selectedReasoningEffortRaw
                    session.selectedReasoningEffortRaw = effort == "low" ? "high" : "low"
                    session.selectedReasoningEffortRaw = effort
                }
                return .committed
            })
            XCTAssertTrue(reachedFence)
            XCTAssertEqual(result, .blocked(.endpointInvalidated))
            XCTAssertEqual(session.selectedModelRaw, before)
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testPendingProviderSummaryPreventsComputerUseArmingBeforePreflight() async throws {
        let fixture = try await makeFixture()
        seedSwitchSource(fixture, agent: .codexExec)
        let host = fixture.viewModel.test_runtimeHost
        let session = fixture.session
        let command = try host.scope.admit(session: session)
        XCTAssertFalse(host.scope.handoff.hasPendingProviderSwitch(for: session))
        let result = await host.scope.handoff.generateProviderSwitchSummary(
            .init(
                rowID: UUID(),
                destination: .openCode,
                model: "other",
                wordLimit: 100,
                stopFence: AgentRunStartStopFence(session: session),
                context: nil
            ),
            command: command, testGenerate: { source, _, _ in
                XCTAssertTrue(host.scope.handoff.hasPendingProviderSwitch(for: source))
                let prep = await host.w25_prepareComputerUseArming(
                    tabID: source.tabID, expectedSessionIdentity: ObjectIdentifier(source),
                    expectedAttachment: host.scope.presentation.admissionAttachment(for: source)
                )
                guard case .busy = prep.outcome else { return XCTFail("Arming crossed an unsettled provider summary") }
                XCTAssertNil(source.codexComputerUseArmingRequestID)
            }
        )
        guard case .started = result else { return XCTFail("Summary did not enter the generation callback") }
    }

    func testArmedCodexRefusesPreSendProviderWritesBeforeTeardown() async throws {
        let fixture = try await makeFixture()
        seedSwitchSource(fixture, agent: .codexExec, turns: [])
        let session = fixture.session
        let host = fixture.viewModel.test_runtimeHost
        session.hasSentFirstMessage = false
        let activation = CodexComputerUseActivation(id: UUID(), createdAt: Date())
        session.pendingCodexComputerUseActivation = activation
        let before = SwitchState(fixture)
        XCTAssertTrue(session.isProviderSelectionLocked)
        XCTAssertFalse(session.permitsMCPProviderSelection(.openCode))
        XCTAssertTrue(session.permitsMCPProviderSelection(.codexExec))
        let owner = AgentModeViewModel.ModelSelectionOwner(
            host: ObjectIdentifier(host), session: ObjectIdentifier(session), tabID: session.tabID,
            binding: session.persistentSessionBindingIdentity, generation: session.bindingTransitionGeneration
        )
        let native = host.w25_applyModelSelection(owner: owner, agent: .openCode, model: "other", changingProvider: true)
        XCTAssertEqual(native?.applied, false)
        XCTAssertEqual(SwitchState(fixture), before)
        host.scope.administration.applyProviderAvailabilityNormalization(
            tabID: session.tabID, agent: .openCode, modelRaw: "other", codexCoordinator: host.codexCoordinator
        )
        XCTAssertEqual(SwitchState(fixture), before)
        do {
            try await host.configureMCPModel(
                for: session, selection: .init(agent: .openCode, modelRaw: "other"),
                reasoningEffortRaw: nil, parameters: [], requireAdmission: {}
            )
            XCTFail("MCP changed an armed provider")
        } catch {
            XCTAssertEqual(SwitchState(fixture), before)
        }
        let model = try advertisedClaudeModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let result = await setModel(fixture, modelID: model)
        XCTAssertEqual(switchCode(result), "provider_switch_blocked")
        XCTAssertEqual(SwitchState(fixture), before)
        XCTAssertEqual(session.pendingCodexComputerUseActivation, activation)
        XCTAssertFalse(fixture.events.contains(.save))
    }

    func testArmedMCPMapAndLinkRejectTextOnlyFallbackAcrossCatalogInvalidation() async throws {
        let fixture = try await makeFixture()
        seedSwitchSource(fixture, agent: .codexExec)
        let session = fixture.session
        let host = fixture.viewModel.test_runtimeHost
        let catalog = AgentModelCatalogRuntime.shared
        let registry = catalog.codexRegistry
        let previous = registry.currentLiveModels()
        let key = "CodexDynamicModelRecords"
        let saved = UserDefaults.standard.object(forKey: key)
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer {
            CodexComputerUseWorkflow.setEnabledForTesting(nil)
            registry.updateLiveModels(previous)
            UserDefaults.standard.set(saved, forKey: key)
            catalog.invalidate(.codexExec)
        }
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let activation = session.pendingCodexComputerUseActivation
        let before = SwitchState(fixture)
        let base = "gpt-6.1-sol"
        let low = base + "-low"
        registry.updateLiveModels([
            .init(
                id: base,
                model: base,
                displayName: base,
                description: "",
                isDefault: true,
                supportedReasoningEfforts: [.init(reasoningEffort: "medium", description: "")],
                defaultReasoningEffort: "medium",
                inputModalities: ["text"]
            ),
            .init(
                id: base + "-high",
                model: base + "-high",
                displayName: "Separate model",
                description: "",
                isDefault: false,
                supportedReasoningEfforts: [],
                defaultReasoningEffort: nil,
                inputModalities: ["image"]
            )
        ])
        _ = AgentModelCatalog.options(for: .codexExec, availability: .init())
        XCTAssertEqual(catalog.codexInputModalities(for: low), ["text"])
        catalog.invalidate(.codexExec)
        XCTAssertNil(catalog.codexInputModalities(for: low))
        XCTAssertTrue(host.permitsModelSelection(session, agent: .codexExec, raw: base + "-high"))
        do {
            try await host.configureMCPModel(
                for: session, selection: .init(agent: .codexExec, modelRaw: low),
                reasoningEffortRaw: nil, parameters: [], requireAdmission: {}
            )
            XCTFail("An invalidated catalog must not turn a text-only fallback into an unknown model")
        } catch let MCPError.invalidParams(message) {
            XCTAssertEqual(message, AgentSessionLinkSendFailure.targetBusy.message)
        }
        XCTAssertEqual(SwitchState(fixture), before)
        XCTAssertEqual(session.pendingCodexComputerUseActivation, activation)
        XCTAssertNil(catalog.codexInputModalities(for: low))

        // A retained choice can be advertised without capabilities before the full refresh.
        let modelID = advertiseModel(low, agent: .codexExec)
        let choices = catalog.advertisedSelections(for: .codexExec, availability: .init())
        XCTAssertEqual(choices.map(\.id.rawValue), [modelID])
        XCTAssertNil(choices.first?.option.inputModalities)
        for current in [nil, modelID] {
            XCTAssertTrue(AgentsMapDirectSendRouting.modelIDs(choices, policy: .armedCodex, v2: true, after: current).isEmpty)
        }
        host.w25_refreshSnapshotCache(for: session)
        let snapshot = try XCTUnwrap(host.w25_tabSessionSnapshotSync(forTabID: session.tabID))
        let viewModel = fixture.viewModel
        await MainActor.run {
            XCTAssertFalse(viewModel.w25_canSelectModel(low, snapshot: snapshot))
            XCTAssertTrue(viewModel.w25_canSelectModel(base + "-high", snapshot: snapshot))
        }
        let result = await setModel(fixture, modelID: modelID)
        XCTAssertEqual(result, .blocked(.targetNotIdle))
        XCTAssertEqual(SwitchState(fixture), before)
        XCTAssertEqual(session.pendingCodexComputerUseActivation, activation)
    }

    func testArmedCodexAdmitsImageEffortAndFencesTransitionsAndActivationReplacement() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer {
            CodexComputerUseWorkflow.setEnabledForTesting(nil)
            AgentModelCatalogRuntime.shared.invalidate(.codexExec)
        }
        let fixture = try await makeFixture()
        let host = fixture.viewModel.test_runtimeHost
        let session = fixture.session
        defer { session.saveDebounceTask?.cancel() }
        seedSwitchSource(fixture, agent: .codexExec)
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let original = session.pendingCodexComputerUseActivation
        let policy = host.modelDestinationPolicy(for: session)
        XCTAssertTrue(policy.permits(.codexExec, inputModalities: nil))
        XCTAssertTrue(policy.permits(.codexExec, inputModalities: ["text", "image"]))
        XCTAssertFalse(policy.permits(.codexExec, inputModalities: ["text"]))
        XCTAssertFalse(policy.permits(.openCode, inputModalities: ["image"]))
        host.codexCoordinator.codexControllerRetirementTaskByTabID[session.tabID] = (UUID(), Task<Void, Never> {}, true)
        XCTAssertEqual(host.modelDestinationPolicy(for: session), .blocked)
        host.codexCoordinator.codexControllerRetirementTaskByTabID[session.tabID] = nil
        let release = session.holdCodexComputerUseAdmission()
        XCTAssertEqual(host.modelDestinationPolicy(for: session), .blocked)
        release()
        let model = advertiseModel("example-high", agent: .codexExec)
        let result = await setModel(fixture, modelID: model, liveness: {
            AgentsMapDirectSendRouting.modelLiveness(session, switching: false, isCurrent: true)
        })
        guard case .accepted = result else { return XCTFail("Armed model refused: \(result)") }
        XCTAssertEqual(session.selectedModelRaw, "example-high")
        XCTAssertEqual(session.pendingCodexComputerUseActivation, original)
        let next = advertiseModel("example-low", agent: .codexExec)
        let stale = await setModel(fixture, modelID: next, fence: {
            session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
            return .committed
        })
        XCTAssertEqual(stale, .blocked(.targetNotIdle))
        XCTAssertEqual(session.selectedModelRaw, "example-high")
        session.pendingHandoff.payload = "handover"
        XCTAssertEqual(host.modelDestinationPolicy(for: session), .blocked)
        session.pendingHandoff = .init()
        CodexComputerUseWorkflow.setEnabledForTesting(false)
        XCTAssertEqual(host.modelDestinationPolicy(for: session), .blocked)
        session.pendingCodexComputerUseActivation = nil
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false)
        XCTAssertEqual(host.modelDestinationPolicy(for: session), .blocked)
    }

    func testMapSwitchAcceptsOwnClaimButFencesRetirement() async throws {
        for revoked in [false, true] {
            let fixture = try await makeFixture()
            let session = fixture.session
            seedSwitchSource(fixture, agent: .codexExec)
            let modelID = advertiseModel("test-destination", agent: .antigravity)
            defer {
                session.saveDebounceTask?.cancel()
                AgentModelCatalogRuntime.shared.invalidate(.antigravity)
            }
            let generation = session.controlGeneration
            var fences = 0
            let result = await fixture.viewModel.test_linkExecution.agentSessionLinkPerformSetModel(
                to: fixture.candidate, modelID: modelID,
                liveness: {
                    AgentsMapDirectSendRouting.modelLiveness(session, switching: true, isCurrent: session.controlGeneration == generation)
                },
                availability: { Self.everyAgent }, reauthorize: {
                    fences += 1
                    return revoked && fences == 2 ? .linkRevoked : .committed
                }
            )
            XCTAssertEqual(fences, 2)
            if revoked {
                XCTAssertEqual(result, .blocked(.linkRevoked))
                XCTAssertEqual(session.selectedAgent, .codexExec)
            } else {
                guard case .accepted = result else { return XCTFail("Own switch claim was refused: \(result)") }
                XCTAssertEqual(session.selectedAgent, .antigravity)
            }
            XCTAssertNil(session.activeComposerSubmitAttempt)
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testSetModelSwitchesIdleSessionAcrossProvidersWithOneSave() async throws {
        for (source, destination) in [
            (AgentProviderKind.claudeCode, AgentProviderKind.codexExec), (.codexExec, .claudeCode),
            (.claudeCode, .antigravity), (.antigravity, .claudeCode), (.codexExec, .antigravity),
            (.antigravity, .codexExec), (.claudeCode, .claudeCodeGLM)
        ] {
            let label = "\(source.rawValue) to \(destination.rawValue)"
            let fixture = try await makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            let session = fixture.session
            seedSwitchSource(fixture, agent: source)
            let cutoff = session.items.last?.id
            let binding = session.persistentSessionBindingIdentity
            let raw = destination == .antigravity ? "test-native" : "test-native:high"
            let modelID = try destination == .claudeCode ? advertisedClaudeModel() : advertiseModel(raw, agent: destination)
            defer { AgentModelCatalogRuntime.shared.invalidate(destination) }
            let selection = try AgentModelCatalogRuntime.shared.selection(modelID, availability: Self.everyAgent)
            var fences = 0
            let result = await fixture.viewModel.test_linkExecution.agentSessionLinkPerformSetModel(
                to: fixture.candidate, modelID: modelID, liveness: { Self.liveLiveness },
                availability: { Self.everyAgent }, reauthorize: { fences += 1
                    return .committed
                }
            )
            guard case let .accepted(receipt) = result else {
                XCTFail("\(label): \(result)")
                continue
            }
            XCTAssertEqual(receipt.providerSwitch, .init(handover: "newest_turns", isSaved: true), label)
            XCTAssertEqual(session.selectedAgent, destination, label)
            XCTAssertEqual(session.selectedModelRaw, selection.storedModelRaw, label)
            XCTAssertEqual(session.selectedReasoningEffortRaw, selection.reasoningEffortRaw, label)
            XCTAssertNil(session.providerSessionID, label)
            XCTAssertNil(session.codexConversationID, label)
            XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .ready, label)
            XCTAssertEqual(session.pendingHandoff.sourceItemID, cutoff, label)
            // Only a reference is stored. The next send adds the turns.
            XCTAssertEqual(session.pendingHandoff.payload?.contains("<repoprompt_provider_handover "), true, label)
            XCTAssertEqual(session.pendingHandoff.payload?.contains("Fixed it"), false, label)
            XCTAssertEqual(session.persistentSessionBindingIdentity, binding, label)
            XCTAssertEqual(session.items.count(where: { $0.recoveryDiagnostic?.reason == "providerSwitch" }), 1, label)
            XCTAssertEqual(fences, 2, "\(label): authority is checked before detach and again before commit")
            XCTAssertEqual(fixture.events.count(.save), 1, label)
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated), "\(label): no provider is contacted")
            XCTAssertNil(session.activeComposerSubmitAttempt, label)
            XCTAssertNil(fixture.viewModel.test_handoff.providerSwitchMutation, label)
        }
    }

    private static let everyAgent = AgentModelCatalog.AvailabilityContext(
        antigravityAvailable: true, zaiConfigured: true
    )

    func testSetModelProviderSwitchNeverInterruptsWorkOrAnswersPrompts() async throws {
        let modelID = advertiseModel(agent: .codexExec)
        defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
        let blockers: [(String, (AgentModeViewModel.TabSession) -> Void)] = [
            ("running", { $0.runState = .running }),
            ("approval", { $0.runState = .waitingForApproval }),
            ("question", { $0.runState = .waitingForQuestion }),
            ("queued follow-up", { $0.mcpFollowUpRunPending = true })
        ]
        for (label, block) in blockers {
            let fixture = try await makeFixture()
            seedSwitchSource(fixture)
            block(fixture.session)
            let before = SwitchState(fixture), state = fixture.session.runState
            let result = await setModel(fixture, modelID: modelID, fence: {
                XCTFail("\(label): a busy session must refuse before authorization")
                return .committed
            })
            guard case .blocked(.targetNotIdle) = result else { return XCTFail("\(label): \(result)") }
            XCTAssertEqual(SwitchState(fixture), before, label)
            XCTAssertEqual(fixture.session.runState, state, label)
            XCTAssertFalse(fixture.events.contains(.save), label)
            fixture.session.runState = .idle
        }
    }

    func testSetModelProviderSwitchKeepsUnresolvedCompaction() async throws {
        let modelID = advertiseModel(agent: .codexExec)
        defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
        let cases: [(String, String, (AgentModeViewModel.TabSession) -> Void)] = [
            ("provider_switch_blocked", "pending_self_compact", {
                $0.selfCompactState = .init(latest: .malformedRecovery())
            }),
            // Sendable, so `target_not_idle` and its `wait` advice would loop.
            ("provider_switch_blocked", "Send it a message first.", {
                $0.selfCompactState = .init(active: .init(idempotencyKey: "parked", note: "Keep going.", phase: .parked))
            })
        ]
        for (code, reason, block) in cases {
            let fixture = try await makeFixture()
            seedSwitchSource(fixture)
            block(fixture.session)
            let before = SwitchState(fixture)
            let result = await setModel(fixture, modelID: modelID)
            guard case let .switchRefused(actual, detail, _) = result else { return XCTFail("\(code): \(result)") }
            XCTAssertEqual(actual, code)
            XCTAssertTrue(detail.contains(reason), detail)
            XCTAssertEqual(SwitchState(fixture), before, code)
        }
    }

    func testSetModelRefusesArmedOrStrayComputerUseBeforeDetaching() async throws {
        for source in [AgentProviderKind.codexExec, .claudeCode] {
            let fixture = try await makeFixture()
            seedSwitchSource(fixture, agent: source)
            let destination: AgentProviderKind = source == .codexExec ? .claudeCode : .codexExec
            let modelID = try destination == .claudeCode ? advertisedClaudeModel() : advertiseModel(agent: destination)
            defer { AgentModelCatalogRuntime.shared.invalidate(destination) }
            let activation = CodexComputerUseActivation(id: UUID(), createdAt: Date())
            fixture.session.pendingCodexComputerUseActivation = activation
            let before = SwitchState(fixture)
            let result = await setModel(fixture, modelID: modelID, fence: {
                XCTFail("An activation must block switching before authorization")
                return .committed
            })
            guard case let .switchRefused(code, detail, _) = result else { return XCTFail("\(source): \(result)") }
            XCTAssertEqual(code, "provider_switch_blocked")
            XCTAssertTrue(detail.contains("computer_use_armed"))
            XCTAssertEqual(fixture.session.pendingCodexComputerUseActivation, activation)
            XCTAssertEqual(SwitchState(fixture), before)
            XCTAssertFalse(fixture.events.contains(.save))
        }
    }

    func testSetModelProviderSwitchNeverWidensAccess() async throws {
        // A Codex override does not apply to Claude, which then falls back to its own restricted
        // level. Full Access on the destination comes from the user's settings for that provider.
        for (label, claudeLevel, codexLevel, allowed) in [
            ("restricted to full", ClaudeAgentToolPreferences.PermissionLevel.fullAccess, CodexAgentToolPreferences.PermissionLevel.autoReview, false),
            ("full to full", .fullAccess, .fullAccess, true),
            ("read only to restricted", .requireApproval, .readOnly, false),
            ("restricted to restricted", .requireApproval, .autoReview, true)
        ] {
            let fixture = try await makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            seedSwitchSource(fixture, agent: .codexExec)
            let restore = pinPermissions(
                fixture, direct: [.claude(.requireApproval), .codex(.autoReview)], subagent: [.claude(claudeLevel), .codex(codexLevel)]
            )
            defer { restore() }
            // The current profile never mentions Claude: only recomputing it reveals Full Access.
            fixture.session.permissionProfile = .providerOverride(.codex(codexLevel))
            try installControlContext(fixture)
            let modelID = try advertisedClaudeModel()
            defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
            let before = SwitchState(fixture)
            let result = await setModel(fixture, modelID: modelID)
            if allowed {
                guard case .accepted = result else { return XCTFail("\(label): \(result)") }
                XCTAssertEqual(fixture.session.permissionProfile, .providerOverride(.claude(claudeLevel)), label)
            } else {
                XCTAssertEqual(switchCode(result), "provider_switch_blocked", "\(label): \(result)")
                XCTAssertEqual(SwitchState(fixture), before, label)
            }
            XCTAssertNil(fixture.session.pendingCodexComputerUseActivation, label)
        }
    }

    /// The same change that is refused to an agent above. The person sees the access level in the composer.
    func testAPersonMaySwitchToAProviderWithMoreAccess() async throws {
        for (claudeLevel, codexLevel) in [
            (ClaudeAgentToolPreferences.PermissionLevel.fullAccess, CodexAgentToolPreferences.PermissionLevel.autoReview),
            (.requireApproval, .readOnly)
        ] {
            let fixture = try await makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            seedSwitchSource(fixture, agent: .codexExec)
            fixture.session.permissionProfile = .userConfigured
            let restore = pinPermissions(fixture, direct: [.claude(claudeLevel), .codex(codexLevel)], subagent: [])
            defer { restore() }
            let modelID = try advertisedClaudeModel()
            defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
            let refused = await setModel(fixture, modelID: modelID)
            XCTAssertEqual(switchCode(refused), "provider_switch_blocked", "\(refused)")
            let picked = try await fixture.viewModel.test_handoff.applyPick(
                .init(agent: .claudeCode, modelRaw: XCTUnwrap(AgentModelSelectionID.parse(modelID)).modelRaw),
                tabID: fixture.tabID, binding: fixture.session.currentRestorationBindingToken
            )
            await picked.running?.value
            XCTAssertEqual(picked.result, .settled)
            XCTAssertEqual(fixture.session.selectedAgent, .claudeCode)
            XCTAssertEqual(fixture.session.permissionProfile, .userConfigured)
        }
    }

    /// Sets the user's own levels and the custom sub-agent levels, so developer defaults cannot
    /// decide a result. The returned closure puts the previous values back.
    private func pinPermissions(
        _ fixture: Fixture, direct: [AgentProviderPermissionLevelID], subagent: [AgentProviderPermissionLevelID]
    ) -> @AgentSessionActor () -> Void {
        let service = fixture.viewModel.test_runtimeHost.providerBindingService
        let policy = service.subagentPermissionPolicy()
        let agents: [AgentProviderBindingID: AgentProviderKind] = [
            .claude: .claudeCode, .codex: .codexExec, .antigravity: .antigravity
        ]
        let oldDirect = direct.compactMap { level in
            agents[level.providerID].map { service.preferences.effectivePermissionLevel(for: $0, profile: .userConfigured) }
        }
        let oldSubagent = subagent.map { service.providerSubagentPermissionLevel(for: $0.providerID) }
        XCTAssertEqual(oldDirect.count, direct.count, "Every pinned provider must be restorable")
        let (defaults, secureStore) = (service.preferences.defaults, service.preferences.securePermissions)
        let write = { (level: AgentProviderPermissionLevelID) in
            AgentProviderPreferenceSnapshotStore.writePermissionLevel(level, defaults: defaults, securePermissions: secureStore)
        }
        service.setSubagentPermissionPolicy(.custom)
        direct.forEach(write)
        subagent.forEach { service.setProviderSubagentPermissionLevel($0, for: $0.providerID) }
        return {
            oldDirect.forEach(write)
            oldSubagent.forEach { service.setProviderSubagentPermissionLevel($0, for: $0.providerID) }
            service.setSubagentPermissionPolicy(policy)
        }
    }

    /// Control is not persisted, but the origin that lets `agent_run.steer` reinstall it is. The
    /// restored session must therefore be held to the sub-agent levels it is not using right now.
    func testSetModelProviderSwitchHoldsARestoredChildToBothPolicies() async throws {
        let restricted: [AgentProviderPermissionLevelID] = [.claude(.requireApproval), .codex(.autoReview)]
        let cases: [(String, [AgentProviderPermissionLevelID], [AgentProviderPermissionLevelID], Bool, Bool)] = [
            ("sub-agent levels widen", restricted, [.claude(.fullAccess), .codex(.readOnly)], true, false),
            ("own levels widen", [.claude(.fullAccess), .codex(.autoReview)], restricted, true, false),
            ("neither widens", restricted, restricted, true, true),
            ("the user's own session never becomes a sub-agent", restricted, [.claude(.fullAccess), .codex(.readOnly)], false, true)
        ]
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        for (label, direct, subagent, isChild, allowed) in cases {
            for origin in isChild ? ["parent", "mcp", "controlled"] : ["user"] {
                let fixture = try await makeFixture()
                defer { fixture.session.saveDebounceTask?.cancel() }
                seedSwitchSource(fixture, agent: .codexExec)
                fixture.session.permissionProfile = .userConfigured
                if origin == "parent" { fixture.session.parentSessionID = UUID() }
                if origin == "mcp" { fixture.session.isMCPOriginated = true }
                let restore = pinPermissions(fixture, direct: direct, subagent: subagent)
                defer { restore() }
                if origin == "controlled" {
                    fixture.session.permissionProfile = fixture.viewModel.test_runtimeHost.providerBindingService
                        .permissionProfileForMCPActivation(isSubagent: true, provider: .codex)
                    try installControlContext(fixture)
                }
                let candidate = try XCTUnwrap(
                    fixture.viewModel.test_linkExecution.agentSessionLinkModelCandidate(for: fixture.candidate.domainEndpoint)
                )
                let before = SwitchState(fixture)
                let result = try await fixture.viewModel.test_linkExecution.agentSessionLinkPerformSetModel(
                    to: candidate, modelID: advertisedClaudeModel(), liveness: { Self.liveLiveness },
                    availability: { .init() }, reauthorize: { .committed }
                )
                if allowed {
                    guard case .accepted = result else { return XCTFail("\(label), \(origin): \(result)") }
                } else {
                    guard case let .switchRefused(code, detail, _) = result else { return XCTFail("\(label), \(origin): \(result)") }
                    XCTAssertEqual(code, "provider_switch_blocked")
                    XCTAssertEqual(detail.contains("for sub-agents"), label == "sub-agent levels widen", detail)
                    XCTAssertEqual(SwitchState(fixture), before, "\(label), \(origin)")
                }
            }
        }
    }

    func testSetModelProviderSwitchComparesAccessForEveryProviderPair() async throws {
        let cases: [(AgentProviderPermissionLevelID, AgentProviderPermissionLevelID, Bool)] = [
            (.claude(.requireApproval), .codex(.fullAccess), false), (.claude(.fullAccess), .codex(.fullAccess), true),
            (.claude(.fullAccess), .codex(.readOnly), true), (.claude(.requireApproval), .antigravity(.yolo), false),
            (.claude(.requireApproval), .antigravity(.autoEdit), true), (.codex(.readOnly), .antigravity(.default), false),
            (.codex(.fullAccess), .antigravity(.yolo), true), (.antigravity(.autoEdit), .codex(.fullAccess), false),
            (.antigravity(.yolo), .claude(.fullAccess), true)
        ]
        let agents: [AgentProviderBindingID: AgentProviderKind] = [
            .claude: .claudeCode, .codex: .codexExec, .antigravity: .antigravity
        ]
        for (source, destination, allowed) in cases {
            let label = "\(source) to \(destination)"
            let fixture = try await makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            let from = try XCTUnwrap(agents[source.providerID]), to = try XCTUnwrap(agents[destination.providerID])
            seedSwitchSource(fixture, agent: from)
            fixture.session.permissionProfile = .userConfigured
            let restore = pinPermissions(fixture, direct: [source, destination], subagent: [])
            defer { restore() }
            let modelID = try to == .claudeCode ? advertisedClaudeModel() : advertiseModel("test-native", agent: to)
            defer { AgentModelCatalogRuntime.shared.invalidate(to) }
            let result = await fixture.viewModel.test_linkExecution.agentSessionLinkPerformSetModel(
                to: fixture.candidate, modelID: modelID, liveness: { Self.liveLiveness },
                availability: { Self.everyAgent }, reauthorize: { .committed }
            )
            if allowed {
                guard case .accepted = result else { return XCTFail("\(label): \(result)") }
            } else {
                XCTAssertEqual(switchCode(result), "provider_switch_blocked", "\(label): \(result)")
            }
            XCTAssertEqual(fixture.session.selectedAgent, allowed ? to : from, label)
        }
    }

    /// Ending control resets the profile without replacing the writer, so nothing else notices.
    func testSetModelProviderSwitchStopsWhenMCPControlEndsDuringRetirement() async throws {
        let fixture = try await makeFixture()
        seedSwitchSource(fixture)
        let restore = pinPermissions(
            fixture, direct: [.claude(.requireApproval), .codex(.autoReview)], subagent: [.claude(.requireApproval), .codex(.autoReview)]
        )
        defer { restore() }
        fixture.session.permissionProfile = .providerOverride(.claude(.requireApproval))
        try installControlContext(fixture)
        let modelID = advertiseModel(agent: .codexExec)
        defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
        var fences = 0
        let result = await setModel(fixture, modelID: modelID, fence: {
            fences += 1
            if fences == 2 { await self.endControl(fixture.viewModel, fixture.session) }
            return .committed
        })
        guard case .blocked(.targetNotIdle) = result else { return XCTFail("\(result)") }
        XCTAssertNil(fixture.session.mcpControlContext)
        XCTAssertEqual(fixture.session.permissionProfile, .userConfigured, "The ended override must not come back")
        XCTAssertEqual(fixture.session.selectedAgent, .claudeCode)
        XCTAssertEqual(fixture.session.providerSessionID, "source-thread")
        XCTAssertFalse(fixture.events.contains(.save))
    }

    private func endControl(_ viewModel: AgentModeViewModel, _ session: AgentModeViewModel.TabSession) async {
        guard let context = session.mcpControlContext else { return XCTFail("Fixture must be under MCP control") }
        let approvalStore = await MainActor.run { viewModel.applyEditsApprovalStore }
        XCTAssertNotNil(viewModel.test_mcp.detachControlContext(
            session: session, expectedContext: context, approvalStore: approvalStore,
            cleanupRegistration: false, requireInactive: false, publishChanges: true
        ))
    }

    func testSetModelProviderSwitchTellsAnIdleSiblingWhyItMustWait() async throws {
        let fixture = try await makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel() }
        seedSwitchSource(fixture)
        let vm = fixture.viewModel
        let siblingTab = UUID(), siblingID = UUID()
        await MainActor.run {
            fixture.manager.workspaces[0].composeTabs.append(ComposeTabState(id: siblingTab))
            fixture.manager.activeWorkspace = fixture.manager.workspaces[0]
        }
        await vm.test_syncWorkspaceInputsToRuntime()
        let sibling = await vm.session(for: siblingTab)
        defer { sibling.saveDebounceTask?.cancel() }
        sibling.selectedAgent = .claudeCode
        sibling.permissionProfile = .mcpSafeDefaults
        sibling.hasLoadedPersistedState = true
        let siblingBinding = await vm.test_installPersistentSessionBinding(sessionID: siblingID, on: sibling, updateWorkspaceMetadata: true)
        _ = try XCTUnwrap(siblingBinding)
        sibling.recordRestorationAuthoritative(.persistedPayloadApplied)
        await syncTabSessionSnapshot(vm, session: sibling)
        let rawCandidate = await vm.agentSessionLinkCandidate(
            tabID: siblingTab, sessionID: siblingID, tabName: "Sibling", isWindowClosing: false
        )
        let candidate = try XCTUnwrap(rawCandidate)
        let modelID = advertiseModel(agent: .codexExec)
        defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
        func switchSibling() async -> AgentSessionLinkModelOutcome {
            await vm.test_linkExecution.agentSessionLinkPerformSetModel(
                to: candidate, modelID: modelID, liveness: { Self.liveLiveness }, availability: { .init() }, reauthorize: { .committed }
            )
        }
        var contended: AgentSessionLinkModelOutcome?
        guard case .accepted = await setModel(fixture, modelID: modelID, fence: {
            if contended == nil { contended = await switchSibling() }
            return .committed
        }) else { return XCTFail("The first switch must finish") }
        guard case let .switchRefused(code, detail, retryable)? = contended else {
            return XCTFail("Waiting for an already sendable sibling would loop: \(String(describing: contended))")
        }
        XCTAssertEqual(code, "provider_switch_blocked")
        XCTAssertTrue(detail.contains("Another session is switching provider"), detail)
        XCTAssertTrue(retryable)
        XCTAssertEqual(sibling.selectedAgent, .claudeCode)
        guard case .accepted = await switchSibling() else { return XCTFail("The sibling can switch once the first settles") }
    }

    private func installControlContext(_ fixture: Fixture) throws {
        let session = fixture.session
        let command = try XCTUnwrap(fixture.viewModel.test_linkExecution.admit(fixture.candidate))
        session.mcpControlContext = .init(
            sessionID: fixture.sessionID, activationID: UUID(), writerIdentity: command.identity,
            registration: .init(runtimeID: UUID(), runtimeGeneration: 1, sessionID: fixture.sessionID, generation: 1),
            currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
            originatingConnectionID: nil, interactionTransport: .mcp(sessionID: fixture.sessionID, originatingConnectionID: nil),
            suppressUserNotifications: true, forceAutoEditEnabled: false, autoEditEnabledBeforeOverride: false,
            taskLabelKind: nil, autoEditOverride: nil
        )
    }

    func testSetModelProviderSwitchKeepsThreadWhenAuthorityEndsDuringRetirement() async throws {
        for refusedFence in [1, 2] {
            let fixture = try await makeFixture()
            seedSwitchSource(fixture)
            let modelID = advertiseModel(agent: .codexExec)
            defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
            let before = SwitchState(fixture)
            var fences = 0
            let result = await setModel(fixture, modelID: modelID, fence: {
                fences += 1
                return fences == refusedFence ? .managementRevoked : .committed
            })
            guard case .blocked(.managementRevoked) = result else { return XCTFail("fence \(refusedFence): \(result)") }
            XCTAssertEqual(fences, refusedFence)
            XCTAssertEqual(SwitchState(fixture), before, "The next turn must resume the original thread")
            XCTAssertFalse(fixture.events.contains(.save))
        }
    }

    /// Building a long handover takes time after the old provider has stopped. Both chats stay open here.
    func testSetModelProviderSwitchRefusesAGrantRevokedWhileTheHandoverIsBuilt() async throws {
        let fixture = try await makeFixture()
        seedSwitchSource(fixture)
        let command = try XCTUnwrap(fixture.viewModel.test_linkExecution.admit(fixture.candidate))
        let before = SwitchState(fixture)
        var revoked = false
        let result = await fixture.viewModel.test_handoff.switchProvider(
            to: .init(agent: .codexExec, modelRaw: "test-native:high"), origin: .agent, command: command,
            overrides: .init(beforeHandover: { revoked = true }),
            recheck: { nil }, reauthorize: { revoked ? .managementRevoked : .committed }
        )
        XCTAssertTrue(revoked)
        guard case .blocked(.managementRevoked) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(SwitchState(fixture), before, "The next turn must resume the original thread")
        XCTAssertFalse(fixture.events.contains(.save))
    }

    func testSetModelProviderSwitchReportsWhetherAFailedSaveRolledBack() async throws {
        for beforeWrite in [true, false] {
            let fixture = try await makeFixture(saverBehavior: .fail)
            defer {
                fixture.session.isInstallingHandoffWorktreeBindings = false
                fixture.session.saveDebounceTask?.cancel()
            }
            seedSwitchSource(fixture)
            let restore = pinPermissions(
                fixture, direct: [.claude(.requireApproval), .codex(.autoReview)], subagent: [.claude(.requireApproval), .codex(.autoReview)]
            )
            defer { restore() }
            try installControlContext(fixture)
            let modelID = advertiseModel(agent: .codexExec)
            defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
            fixture.session.permissionProfile = .providerOverride(.claude(.requireApproval))
            let before = SwitchState(fixture)
            var fences = 0
            let result = await setModel(fixture, modelID: modelID, fence: {
                fences += 1
                if beforeWrite, fences == 2 { fixture.session.isInstallingHandoffWorktreeBindings = true }
                return .committed
            })
            if beforeWrite {
                XCTAssertEqual(switchCode(result), "persistence_failed", "\(result)")
                XCTAssertEqual(SwitchState(fixture), before, "Includes the permission profile and no error row")
            } else {
                guard case let .accepted(receipt) = result else { return XCTFail("\(result)") }
                XCTAssertEqual(receipt.providerSwitch, .init(handover: "newest_turns", isSaved: false))
                XCTAssertEqual(fixture.session.selectedAgent, .codexExec)
                XCTAssertNil(fixture.session.providerSessionID)
                XCTAssertFalse(fixture.session.items.contains { $0.kind == .error })
            }
            XCTAssertNil(fixture.session.pendingCodexComputerUseActivation)
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        }
    }

    /// The switch stores a reference, and the send carries what fits, so no history is too large.
    func testSetModelProviderSwitchDoesNotDependOnHistorySize() async throws {
        let huge = String(repeating: "word ", count: 400_000)
        let modelID = advertiseModel(agent: .codexExec)
        defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
        for (label, turns) in [("huge then small", [("old", huge), ("Newest request", "Newest reply")]), ("only huge", [("only", huge)])] {
            let fixture = try await makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            seedSwitchSource(fixture, turns: turns)
            guard case let .accepted(receipt) = await setModel(fixture, modelID: modelID) else { return XCTFail(label) }
            XCTAssertEqual(receipt.providerSwitch, .init(handover: "newest_turns", isSaved: true), label)
            XCTAssertLessThan(try XCTUnwrap(fixture.session.pendingHandoff.payload).utf8.count, 2048, label)
            let admission = await fixture.viewModel.test_linkExecution.providerSwitchSendAdmission(session: fixture.session, input: "go on")
            guard case let .success(preparation) = admission else { return XCTFail("\(label): \(admission)") }
            let text = try XCTUnwrap(preparation?.handoverText)
            XCTAssertEqual(text.contains("Newest reply"), turns.count == 2, label)
            XCTAssertTrue(text.contains("kind=\"older_turns\""), label)
            XCTAssertLessThanOrEqual(text.utf8.count, AgentProviderHandover.SendAllowance.targetBytes + 2, label)
        }
    }

    func testSetModelProviderSwitchReplacesACorruptPendingHandover() async throws {
        let fixture = try await makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel() }
        seedSwitchSource(fixture)
        fixture.session.pendingHandoff = .init(
            payload: "corrupt", createdAt: Date(), sourceItemID: fixture.session.items.last?.id, providerSwitchDelivery: .ready
        )
        let modelID = advertiseModel(agent: .codexExec)
        defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
        guard case .accepted = await setModel(fixture, modelID: modelID) else { return XCTFail("switch") }
        let admission = await fixture.viewModel.test_linkExecution.providerSwitchSendAdmission(session: fixture.session, input: "go on")
        guard case let .success(preparation) = admission else { return XCTFail("\(admission)") }
        XCTAssertEqual(preparation?.handoverText.contains("Fixed it"), true)
        XCTAssertEqual(preparation?.handoverText.contains("corrupt"), false)
    }

    func testLargestMessageSendsAfterASwitchFromAHugeHistory() async throws {
        // Escaping makes this three times its written size, right at the delivery limit.
        let room = AgentSessionLinkMessageEnvelope.renderedMaxBytes - AgentSessionLinkMessageEnvelope.framingMaxByteCount
        let message = String(repeating: "'", count: room / "&apos;".utf8.count)
        XCTAssertLessThanOrEqual(message.utf8.count, DomainAgentSessionLinkTextBudget.messageMaxBytes)
        for destination in [AgentProviderKind.codexExec, .antigravity] {
            // The test server offers only `model-a`, and a start refuses a model its server does not offer.
            let raw = destination == .codexExec ? AgentModel.gpt61SolMedium.rawValue : "model-a"
            defer { AgentModelCatalogRuntime.shared.invalidate(destination) }
            // A switched send needs dispatch proof. Supply the same transport as the visual send tests.
            let provider: AgentSessionLinkCapturingACPProvider?
            if destination == .antigravity {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                addTeardownBlock { try FileManager.default.removeItem(at: directory) }
                let script = try AgentSessionLinkACPServerScript.write(to: directory)
                provider = AgentSessionLinkCapturingACPProvider(
                    providerID: .antigravity, commandPath: script.path, environment: ["ACP_TEST_ANTIGRAVITY_PROMPT": "1"]
                )
            } else {
                provider = nil
            }
            let fixture = try await makeFixture(acpProvider: provider)
            defer { fixture.session.saveDebounceTask?.cancel() }
            seedSwitchSource(fixture, turns: [("old", String(repeating: "h", count: 2_000_000)), ("Newest request", "Newest reply")])
            let modelID = advertiseModel(raw, agent: destination)
            let result = await fixture.viewModel.test_linkExecution.agentSessionLinkPerformSetModel(
                to: fixture.candidate, modelID: modelID, liveness: { Self.liveLiveness },
                availability: { Self.everyAgent }, reauthorize: { .committed }
            )
            guard case .accepted = result else { return XCTFail("\(destination.rawValue): \(result)") }
            if provider != nil {
                _ = await fixture.viewModel.test_initializeRunService(connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
                    if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
                }, expectedPIDPolicyArmer: { _ in true })
            }
            let outcome = await send(fixture, request: makeRequest(message: message))
            guard case .delivered = outcome else {
                return XCTFail("\(destination.rawValue): a full-size message must be admitted after the switch, got \(outcome)")
            }
            if let provider {
                await fixture.session.agentTask?.value
                XCTAssertFalse(provider.promptedMessages.isEmpty)
            }
        }
    }

    /// The write returned, but its owner no longer vouches for it. It can be neither confirmed nor
    /// rolled back.
    func testSetModelProviderSwitchReportsAnUnconfirmedSaveWhenTheSessionMovesOn() async throws {
        for change in ["renamed", "rebound"] {
            let fixture = try await makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            seedSwitchSource(fixture)
            let modelID = advertiseModel(agent: .codexExec)
            defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
            fixture.driftHook.duringDeliveryFlush = {
                if change == "renamed" {
                    let before = fixture.session.saveRequestGeneration
                    await MainActor.run { fixture.viewModel.renameSession(tabID: fixture.tabID, to: "Renamed") }
                    try? await AsyncTestWait.waitUntil("rename reached session persistence") {
                        fixture.session.saveRequestGeneration > before
                    }
                    return
                }
                fixture.session.testInstallPersistentSessionBinding(sessionID: UUID())
                // A successor may already have picked another agent; the receipt describes this switch.
                fixture.session.selectedAgent = .claudeCode
            }
            guard case let .accepted(receipt) = await setModel(fixture, modelID: modelID) else {
                return XCTFail("\(change): the write may have landed, so this must not claim a rollback")
            }
            XCTAssertEqual(receipt.modelID, modelID, change)
            XCTAssertEqual(receipt.modelRaw, "test-native:high", change)
            XCTAssertEqual(receipt.providerSwitch, .init(handover: "newest_turns", isSaved: false), change)
        }
    }

    func testSetModelProviderSwitchCancelledWhileProbingDoesNotDetach() async throws {
        let fixture = try await makeFixture()
        seedSwitchSource(fixture, agent: .codexExec)
        var caller: Task<AgentSessionLinkModelOutcome, Never>?
        var probes = 0
        fixture.session.codexController = LifecycleNoopCodexController(recorder: fixture.codexEvents, onSnapshot: {
            await AgentSessionActor.run {
                probes += 1
                caller?.cancel()
            }
        })
        let modelID = try advertisedClaudeModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let before = SwitchState(fixture)
        caller = Task { @AgentSessionActor in
            await setModel(fixture, modelID: modelID, fence: {
                XCTFail("A cancelled switch must not spend authority")
                return .committed
            })
        }
        let result = await caller?.value
        guard case .blocked(.endpointInvalidated)? = result else { return XCTFail("\(String(describing: result))") }
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(SwitchState(fixture), before)
        XCTAssertNotNil(fixture.session.codexController)
    }

    /// The session's owner must be able to see and wait for a retirement whose caller has gone.
    func testSetModelProviderSwitchIsAPendingEffectWhileItRetires() async throws {
        let fixture = try await makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel() }
        seedSwitchSource(fixture)
        let modelID = advertiseModel(agent: .codexExec)
        defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
        let entered = AgentSessionLinkStopSignal<Void>(), release = AgentSessionLinkStopSignal<Void>()
        defer { release.finish(()) }
        fixture.session.provider = AgentSessionLinkCapturingHeadlessProvider(onDispose: {
            await entered.finish(())
            await release.value()
        })
        let scope = fixture.viewModel.test_runtimeScope
        let caller = Task { @AgentSessionActor in await setModel(fixture, modelID: modelID) }
        await entered.value()
        XCTAssertEqual(scope.handoff.providerSwitchMutation?.phase, .detached)
        XCTAssertTrue(scope.messageDelivery.hasPending(for: ObjectIdentifier(fixture.session)))
        caller.cancel()
        let drained = Task { @AgentSessionActor in
            await scope.messageDelivery.drain(for: ObjectIdentifier(fixture.session))
            return fixture.session.selectedAgent
        }
        release.finish(())
        let agentAfterDrain = await drained.value
        XCTAssertEqual(agentAfterDrain, .codexExec, "Draining must outlast the commit")
        guard case .accepted = await caller.value else { return XCTFail("Cancelling the caller must not abandon the switch") }
        XCTAssertFalse(scope.messageDelivery.hasPending(for: ObjectIdentifier(fixture.session)))
        XCTAssertNil(scope.handoff.providerSwitchMutation)
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        XCTAssertEqual(fixture.events.count(.save), 1)
    }

    func testSetModelProviderSwitchCompletesWhenCancelledAfterDetach() async throws {
        for cancelledFence in [1, 2] {
            let fixture = try await makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            seedSwitchSource(fixture)
            let modelID = advertiseModel(agent: .codexExec)
            defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
            let before = SwitchState(fixture)
            var fences = 0
            var caller: Task<AgentSessionLinkModelOutcome, Never>?
            caller = Task { @AgentSessionActor in
                await setModel(fixture, modelID: modelID, fence: {
                    fences += 1
                    if fences == cancelledFence { caller?.cancel() }
                    return .committed
                })
            }
            let result = await caller?.value
            if cancelledFence == 1 {
                guard case .blocked(.endpointInvalidated)? = result else { return XCTFail("\(String(describing: result))") }
                XCTAssertEqual(SwitchState(fixture), before)
            } else {
                guard case .accepted? = result else { return XCTFail("\(String(describing: result))") }
                XCTAssertEqual(fixture.session.selectedAgent, .codexExec)
                XCTAssertNil(fixture.session.providerSessionID)
            }
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            XCTAssertNil(fixture.viewModel.test_handoff.providerSwitchMutation)
        }
    }

    func testSetModelProviderSwitchLosesToAnExistingLocalSend() async throws {
        let fixture = try await makeFixture()
        seedSwitchSource(fixture)
        let modelID = advertiseModel(agent: .codexExec)
        defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
        let rawTarget = await MainActor.run { fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session) }
        let target = try XCTUnwrap(rawTarget)
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "local")
        guard case let .claimed(claim) = await fixture.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
            return XCTFail("Fixture must acquire real composer claim")
        }
        let before = SwitchState(fixture)
        guard case .blocked(.targetNotIdle) = await setModel(fixture, modelID: modelID) else { return XCTFail("The local send must win") }
        XCTAssertEqual(SwitchState(fixture), before)
        XCTAssertTrue(fixture.viewModel.test_linkExecution.composerSubmitClaimIsCurrent(claim))
    }

    func testSetModelProviderSwitchRefusesALocalSendWhileAuthorizing() async throws {
        let fixture = try await makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel() }
        seedSwitchSource(fixture)
        let modelID = advertiseModel(agent: .codexExec)
        defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
        let rawTarget = await MainActor.run { fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session) }
        let target = try XCTUnwrap(rawTarget)
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "local")
        let result = await setModel(fixture, modelID: modelID, fence: {
            if case .claimed = await fixture.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) {
                XCTFail("The switch owns the composer until it settles")
            }
            return .committed
        })
        guard case .accepted = result else { return XCTFail("\(result)") }
        await syncTabSessionSnapshot(fixture.viewModel, session: fixture.session)
        let rawNextTarget = await MainActor.run { fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session) }
        let next = try AgentComposerSubmitAttempt(
            id: UUID(), target: XCTUnwrap(rawNextTarget),
            inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "local"
        )
        guard case .claimed = await fixture.viewModel.claimComposerSubmitAttempt(next, requireActiveTabOwnership: false) else {
            return XCTFail("The composer must be free once the switch settles")
        }
    }

    func testSetModelProviderSwitchLeavesActiveTabAndLastUsedDefaultsAlone() async throws {
        func lastUsed() -> [String?] {
            [AgentModeViewModel.lastUsedAgentKey, AgentModeViewModel.lastUsedModelsByAgentKey].map {
                UserDefaults.standard.object(forKey: $0).map { String(describing: $0 as AnyObject) }
            }
        }
        for isVisible in [true, false] {
            let fixture = try await makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            seedSwitchSource(fixture)
            let modelID = advertiseModel(agent: .codexExec)
            defer { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }
            let tabID = isVisible ? fixture.tabID : UUID()
            let (agent, model) = await MainActor.run {
                fixture.viewModel.test_setCurrentTabIDOverride(tabID)
                return (fixture.viewModel.selectedAgent, fixture.viewModel.selectedModelRaw)
            }
            await fixture.viewModel.test_syncWorkspaceInputsToRuntime()
            let defaults = lastUsed()
            guard case .accepted = await setModel(fixture, modelID: modelID) else { return XCTFail("Expected a switch") }
            XCTAssertEqual(fixture.session.selectedAgent, .codexExec)
            if isVisible {
                try await AsyncTestWait.waitUntil("active agent synced after provider switch") {
                    await MainActor.run { fixture.viewModel.selectedAgent == .codexExec }
                }
            }
            let (currentTab, preview, vmAgent, vmModel) = await MainActor.run {
                (
                    fixture.viewModel.currentTabID,
                    fixture.viewModel.providerSwitchPreview,
                    fixture.viewModel.selectedAgent,
                    fixture.viewModel.selectedModelRaw
                )
            }
            XCTAssertEqual(currentTab, tabID)
            XCTAssertEqual(lastUsed(), defaults, "An overseer's choice is not the user's")
            XCTAssertNil(preview)
            if isVisible {
                XCTAssertEqual(vmAgent, .codexExec)
            } else {
                XCTAssertEqual(vmAgent, agent)
                XCTAssertEqual(vmModel, model)
            }
        }
    }

    func testSetModelRejectsRuntimeBindingReplacementDuringFinalFence() async throws {
        let fixture = try await makeFixture()
        let original = fixture.session.selectedModelRaw
        let modelID = advertiseModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let result = await setModel(fixture, modelID: modelID, fence: {
            let rebound = await fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
            )
            XCTAssertNotNil(rebound)
            return .committed
        })
        guard case .blocked(.endpointInvalidated) = result else { return XCTFail("Replaced binding must lose final fence") }
        XCTAssertEqual(fixture.session.selectedModelRaw, original)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testSetModelUsesWriterWithoutPresentationAndDoesNotElectFromSidebar() async throws {
        let fixture = try await makeFixture()
        defer {
            fixture.session.saveDebounceTask?.cancel()
            AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        }
        let runtime = fixture.viewModel.test_linkExecution
        let command = try XCTUnwrap(runtime.admit(fixture.candidate))
        let presentation = command.writer.scope.presentation
        let attachment = presentation.attach(fixture.session, sink: .init(
            activityChanged: { _, _ in }, refresh: { _, _, _ in },
            turnComplete: { _ in }, turnFailed: { _, _ in }
        ))
        presentation.detach(attachment)
        let projectedModel = await MainActor.run { fixture.viewModel.selectedModelRaw }
        let modelID = advertiseModel()
        let result = await setModel(fixture, modelID: modelID, fence: {
            // The sidebar is only a projection; the supplied liveness proof and runtime binding
            // remain current. It must not replace the exact writer's command admission.
            await MainActor.run { fixture.manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID() }
            return .committed
        })
        guard case .accepted = result else { return XCTFail("Detached writer must commit configuration") }
        XCTAssertTrue(command.isCurrent)
        XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
        let currentProjectedModel = await MainActor.run { fixture.viewModel.selectedModelRaw }
        XCTAssertEqual(currentProjectedModel, projectedModel, "Detached presentation is not required for the commit")
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testProgrammaticComposerClaimIgnoresLocalWorkspaceSwitchAndSidebarProjection() async throws {
        let fixture = try await makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel() }
        addTeardownBlock { await MainActor.run { fixture.viewModel.test_setWorkspaceSwitchInFlight(false) } }
        let runtime = fixture.viewModel.test_linkExecution
        let command = try XCTUnwrap(runtime.admit(fixture.candidate))
        fixture.session.draftText = "untouched local draft"
        let generation = fixture.session.draftMutationGeneration
        let vmTarget = await MainActor.run {
            fixture.viewModel.test_setWorkspaceSwitchInFlight(true)
            fixture.manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID()
            return fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session)
        }
        XCTAssertTrue(command.isCurrent)
        XCTAssertNil(vmTarget)
        let target = try XCTUnwrap(runtime.makeComposerSubmitTarget(tabID: fixture.session.tabID, session: fixture.session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
        let claim = try XCTUnwrap(runtime.claimComposerSubmitAttempt(attempt))
        XCTAssertTrue(runtime.composerSubmitClaimIsCurrent(claim))
        XCTAssertEqual(fixture.session.draftText, "untouched local draft")
        XCTAssertEqual(fixture.session.draftMutationGeneration, generation)
        XCTAssertTrue(runtime.releaseComposerSubmitClaim(claim))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testTerminalMaterializationUsesWriterWhileSidebarMismatchStillRefusesPresentation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.session.saveDebounceTask?.cancel() }
        let command = try XCTUnwrap(fixture.viewModel.test_linkExecution.admit(fixture.candidate))
        let canPublishBefore = await MainActor.run { fixture.viewModel.canBuildOrPublishActiveTranscriptBindings(for: fixture.session) }
        XCTAssertTrue(canPublishBefore)
        fixture.session.appendItem(.user("terminal request", sequenceIndex: fixture.session.nextSequenceIndex))
        fixture.session.appendItem(.assistant("terminal answer", sequenceIndex: fixture.session.nextSequenceIndex))
        let pending = fixture.session.derivedTranscriptRefreshTask
        let canPublishAfterMismatch = await MainActor.run {
            fixture.manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID()
            return fixture.viewModel.canBuildOrPublishActiveTranscriptBindings(for: fixture.session)
        }
        XCTAssertTrue(command.isCurrent)
        XCTAssertFalse(canPublishAfterMismatch)

        command.writer.scope.observation.prepareTerminalPublication(for: fixture.session)
        XCTAssertNil(fixture.session.derivedTranscriptRefreshTask)
        XCTAssertTrue(AgentSessionTranscriptRefreshRuntime.isDerivedTranscriptCurrent(for: fixture.session))
        let canPublishAfterMaterialize = await MainActor.run { fixture.viewModel.canBuildOrPublishActiveTranscriptBindings(for: fixture.session) }
        XCTAssertFalse(canPublishAfterMaterialize)
        await pending?.value
    }

    func testSetModelRejectsRetirementDuringReauthorizationWithoutPartialCommit() async throws {
        let fixture = try await makeFixture()
        let command = try XCTUnwrap(fixture.viewModel.test_linkExecution.admit(fixture.candidate))
        let beforeModel = fixture.session.selectedModelRaw
        let beforeEffort = fixture.session.selectedReasoningEffortRaw
        let beforeSave = fixture.session.saveRequestGeneration
        let modelID = advertiseModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let result = await setModel(fixture, modelID: modelID, fence: {
            command.writer.scope.beginRetirement()
            return .committed
        })
        guard case .blocked(.endpointInvalidated) = result else { return XCTFail("Retirement must refuse new configuration") }
        XCTAssertTrue(command.writer.isCurrent)
        XCTAssertFalse(command.isCurrent)
        XCTAssertEqual(fixture.session.selectedModelRaw, beforeModel)
        XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, beforeEffort)
        XCTAssertEqual(fixture.session.saveRequestGeneration, beforeSave)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testDelegatedEffortRequiresLeaseAndExactWriterAtCommit() async throws {
        for boundary in ["current", "revoked", "rebound"] {
            let fixture = try await makeFixture()
            defer { fixture.session.saveDebounceTask?.cancel() }
            let runtime = fixture.viewModel.test_linkExecution
            let command = try XCTUnwrap(runtime.admit(fixture.candidate))
            let beforeEffort = fixture.session.selectedReasoningEffortRaw
            let beforeClaudeEffort = fixture.session.selectedClaudeEffortRaw
            let beforeSave = fixture.session.saveRequestGeneration
            let effort = try XCTUnwrap(AgentModelCatalog.supportedClaudeEfforts(
                forSelectedModelRaw: fixture.session.selectedModelRaw, agentKind: fixture.session.selectedAgent
            ).map(\.rawValue).first { $0 != beforeClaudeEffort })
            let result = runtime.delegationSetReasoningEffort(command: command, effort: effort) {
                if boundary == "rebound" {
                    fixture.session.testInstallPersistentSessionBinding(sessionID: UUID())
                }
                return boundary != "revoked"
            }
            if boundary == "current" {
                guard case .applied(changed: true, _) = result else { return XCTFail("Exact writer should accept effort") }
                XCTAssertEqual(fixture.session.selectedClaudeEffortRaw, effort)
                XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, effort)
                try await AsyncTestWait.waitUntil("view model synced reasoning effort") {
                    await MainActor.run { fixture.viewModel.selectedReasoningEffortRaw == effort }
                }
                let vmEffort = await MainActor.run { fixture.viewModel.selectedReasoningEffortRaw }
                XCTAssertEqual(vmEffort, effort)
                XCTAssertEqual(fixture.session.saveRequestGeneration, beforeSave + 1)
            } else {
                guard case .blocked = result else { return XCTFail("\(boundary) must refuse effort") }
                XCTAssertEqual(fixture.session.selectedClaudeEffortRaw, beforeClaudeEffort)
                XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, beforeEffort)
                XCTAssertEqual(fixture.session.saveRequestGeneration, beforeSave)
            }
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testSetModelNoopStillRefusesBusyAndPostFenceReadinessLoss() async throws {
        let blockers: [(String, (AgentModeViewModel.TabSession) -> Void)] = [
            ("run", { $0.runState = .running }),
            ("follow-up", { $0.mcpFollowUpRunPending = true }),
            ("location", { $0.isChangingExecutionLocation = true })
        ]
        for (label, block) in blockers {
            for duringFence in [false, true] {
                let fixture = try await makeFixture()
                let modelID = advertiseModel()
                fixture.session.selectedModelRaw = "test-native:high"
                fixture.session.selectedReasoningEffortRaw = "high"
                if !duringFence { block(fixture.session) }
                var fences = 0
                let result = await setModel(fixture, modelID: modelID, fence: {
                    fences += 1
                    if duringFence { block(fixture.session) }
                    return .committed
                })
                guard case .blocked(.targetNotIdle) = result else { return XCTFail("\(label): expected idle refusal") }
                XCTAssertEqual(fences, duringFence ? 1 : 0, label)
                XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
                XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
                fixture.session.runState = .idle
                fixture.session.mcpFollowUpRunPending = false
                fixture.session.isChangingExecutionLocation = false
            }
        }
        AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
    }

    func testSetModelRechecksCatalogueAndExactLivenessAfterFinalFence() async throws {
        for removeCatalogue in [false, true] {
            let fixture = try await makeFixture()
            let before = fixture.session.selectedModelRaw
            let modelID = advertiseModel()
            var live = true
            let result = await setModel(fixture, modelID: modelID, liveness: {
                .init(observerEndpointIsLive: live, targetEndpointIsLive: true, targetWindowIsClosing: false)
            }) {
                if removeCatalogue { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                else { live = false }
                return .committed
            }
            if removeCatalogue {
                guard case .refused = result else { return XCTFail("Missing catalogue must fail closed") }
            } else {
                guard case .blocked(.endpointInvalidated) = result else { return XCTFail("Stale endpoint must fail closed") }
            }
            XCTAssertEqual(fixture.session.selectedModelRaw, before)
            XCTAssertFalse(fixture.events.contains(.save))
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testSetModelBackgroundSelectionDoesNotFocusOrOverwriteActiveBindings() async throws {
        let fixture = try await makeFixture()
        let modelID = advertiseModel()
        defer { fixture.session.saveDebounceTask?.cancel()
            AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
        }
        let otherTab = UUID()
        let oldModel = await MainActor.run {
            fixture.viewModel.test_setCurrentTabIDOverride(otherTab)
            return fixture.viewModel.selectedModelRaw
        }
        await fixture.viewModel.test_syncWorkspaceInputsToRuntime()
        guard case .accepted = await setModel(fixture, modelID: modelID) else { return XCTFail("Expected acceptance") }
        let (currentTab, currentModel) = await MainActor.run {
            (fixture.viewModel.currentTabID, fixture.viewModel.selectedModelRaw)
        }
        XCTAssertEqual(currentTab, otherTab)
        XCTAssertEqual(currentModel, oldModel)
        XCTAssertEqual(fixture.session.selectedModelRaw, "test-native:high")
    }

    func testSetModelLosesToComposerClaimDuringFinalHop() async throws {
        let fixture = try await makeFixture()
        let modelID = advertiseModel()
        defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
        let before = fixture.session.selectedModelRaw
        let rawTarget = await MainActor.run { fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session) }
        let target = try XCTUnwrap(rawTarget)
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "local")
        let result = await setModel(fixture, modelID: modelID, fence: {
            guard case .claimed = await fixture.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
                XCTFail("Fixture must acquire real composer claim")
                return .linkRevoked
            }
            return .committed
        })
        guard case .blocked(.targetNotIdle) = result else { return XCTFail("A concurrent ordinary send must win") }
        XCTAssertEqual(fixture.session.selectedModelRaw, before)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertFalse(fixture.events.contains(.save))
    }

    // MARK: - Fixture

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let manager: WorkspaceManagerViewModel
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
        let events: LiveSendEventLog
        let driftHook: LiveSendDriftHook
        let codexEvents: LifecycleRecorder
    }

    /// Lets a test land a lifecycle change inside the delivery flush.
    ///
    /// The flush is the transaction's last await before provider dispatch, so it is exactly where a
    /// close, in-place rebind, or workspace switch can slip between the durable commit and the turn
    /// start.
    @AgentSessionActor
    final class LiveSendDriftHook {
        var duringDeliveryFlush: (@AgentSessionActor () async -> Void)?
    }

    private var retainedViewModels: [AgentModeViewModel] = []

    override func tearDown() async throws {
        let viewModels = retainedViewModels
        retainedViewModels.removeAll()
        await MainActor.run { _ = viewModels }
        try await super.tearDown()
    }

    private func syncTabSessionSnapshot(_ viewModel: AgentModeViewModel, session: AgentTabSession) async {
        viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        if let snapshot = viewModel.test_runtimeHost.w25_tabSessionSnapshotSync(forTabID: session.tabID) {
            await MainActor.run { viewModel.w25_applyTabSessionSnapshot(snapshot) }
        }
    }

    private func makeFixture(
        saverBehavior: LiveSendEventLog.SaverBehavior = .succeed,
        acpProvider: AgentSessionLinkCapturingACPProvider? = nil,
        claudeSendFailure: NativeAgentRuntimeControllerError? = nil,
        claudeSupportsPhysicalSend: Bool = false,
        claudeOnStartOrResume: @escaping @Sendable () async -> Void = {},
        windowID: Int = 1
    ) async throws -> Fixture {
        let events = LiveSendEventLog()
        let codexEvents = LifecycleRecorder()
        let driftHook = LiveSendDriftHook()
        let tabID = UUID()
        let (manager, workspace, viewModel): (WorkspaceManagerViewModel, WorkspaceModel, AgentModeViewModel) = await MainActor.run {
            let fileManager = WorkspaceFilesViewModel()
            let keyManager = KeyManager(
                secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
            )
            let apiSettings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                keyManager: keyManager,
                loadStoredDataOnInit: false,
                antigravityRuntimeInstalledProvider: { acpProvider != nil }
            )
            let prompt = PromptViewModel(
                fileManager: fileManager,
                apiSettingsViewModel: apiSettings,
                windowID: -1,
                settingsManager: WindowSettingsManager(windowID: -1)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: fileManager,
                promptViewModel: prompt,
                performInitialWorkspaceActivation: false
            )
            let workspace = WorkspaceModel(
                name: "Cross-session send",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: tabID)],
                activeComposeTabID: tabID
            )
            manager.workspaces = [workspace]
            manager.activeWorkspace = workspace

            let viewModel = AgentModeViewModel(
                testWindowID: windowID,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    events.record(.providerControllerCreated)
                    return LifecycleNoopCodexController(recorder: codexEvents)
                },
                claudeControllerFactory: { _, _, _, _ in
                    events.record(.providerControllerCreated)
                    return LiveSendStubNativeController(
                        supportsPhysicalSend: claudeSupportsPhysicalSend, sendFailure: claudeSendFailure,
                        onSendEntry: { events.record(.providerSendEntered) }, onSend: { events.record(.providerMessageSent) },
                        onStartOrResume: claudeOnStartOrResume
                    )
                },
                acpProviderFactory: { _, _ in acpProvider },
                acpControllerFactory: { provider, request in
                    events.record(.providerControllerCreated)
                    return try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
                },
                // No real MCP policy work: the transaction only needs the runner to reach its provider
                // handoff, and a real installer would do network/process work in the background.
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true },
                testPromptManager: acpProvider == nil ? nil : prompt
            )
            viewModel.workspaceManager = manager
            viewModel.test_setCurrentTabIDOverride(tabID)
            viewModel.test_setSuppressesAgentSessionPersistence(false)
            return (manager, workspace, viewModel)
        }
        retainedViewModels.append(viewModel)
        await viewModel.test_ensureRuntimeBootstrapped()
        viewModel.test_persistence.saver = { agentSession, _, _ in
            let saveIndex = events.recordSave(items: agentSession.toLiveItems())
            // Runs *inside* the delivery flush, which is the only await between the durable commit
            // and provider dispatch. It is where a close, rebind, or workspace switch actually lands.
            if saveIndex == 0 { await driftHook.duringDeliveryFlush?() }
            switch saverBehavior {
            case .succeed:
                break
            case .fail:
                throw LiveSendEventLog.SaveFailure()
            case .failFirst:
                if saveIndex == 0 { throw LiveSendEventLog.SaveFailure() }
            }
            return URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("\(UUID().uuidString).json")
        }

        let session = await viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        // This transaction starts from an existing restored session, not an unfinished allocation.
        let sessionID = UUID()
        let installedBinding = await viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(installedBinding)
        XCTAssertNotNil(session.operationAdmissionFailureMessage)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.operationAdmissionFailureMessage == nil ? session : nil,
            "The restored fixture must admit operations before exercising transaction gates"
        )
        await syncTabSessionSnapshot(viewModel, session: session)
        let rawCandidate = await viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Build API",
            isWindowClosing: false
        )
        let candidate = try XCTUnwrap(
            rawCandidate,
            "expected a live oversight endpoint candidate"
        )

        return Fixture(
            viewModel: viewModel,
            manager: manager,
            workspaceID: workspace.id,
            tabID: tabID,
            sessionID: sessionID,
            session: session,
            candidate: candidate,
            events: events,
            driftHook: driftHook,
            codexEvents: codexEvents
        )
    }

    /// A synthetic observer incarnation. The observer normally lives in another window, so these
    /// suites never need it to be locally resolvable — only stable and exact.
    private static let observerEndpoint = DomainAgentSessionLinkEndpointIdentity(
        windowID: 2,
        workspaceID: UUID(),
        tabID: UUID(),
        sessionID: UUID(),
        persistentBindingGeneration: UUID(),
        bindingTransitionGeneration: 1
    )

    /// Both endpoints live and the target window open: the ordinary case.
    private static let liveLiveness = AgentSessionLinkSendLiveness(
        observerEndpointIsLive: true,
        targetEndpointIsLive: true,
        targetWindowIsClosing: false
    )

    private func makeRequest(
        message: String = "Please rerun the failing test.",
        workflow: AgentWorkflowDefinition? = nil
    ) -> AgentSessionLinkSendRequest {
        AgentSessionLinkSendRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Planning",
            message: message,
            workflow: workflow
        )
    }

    private func send(
        _ fixture: Fixture,
        request: AgentSessionLinkSendRequest? = nil,
        liveness: @escaping AgentSessionLinkSendLivenessProbe = { liveLiveness },
        commit: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
    ) async -> AgentSessionLinkSendTransactionOutcome {
        await fixture.viewModel.test_linkExecution.agentSessionLinkPerformSend(
            to: fixture.candidate,
            request: request ?? makeRequest(),
            liveness: liveness,
            commitAuthorization: commit
        )
    }

    // MARK: - Durable acceptance and start reporting

    func testAgentsMapIdleVisualClaudeDispatch() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .dispatch)
    }

    func testAgentsMapIdleVisualCodexDispatch() async throws {
        try await assertAgentsMapIdleDispatch(agent: .codexExec, scenario: .dispatch)
    }

    func testAgentsMapIdleVisualClaudeFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .closeDuringConstruction)
    }

    func testAgentsMapIdleVisualCodexFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .codexExec, scenario: .closeDuringConstruction)
    }

    func testAgentsMapIdleVisualAntigravityDispatch() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .dispatch)
    }

    func testAgentsMapIdleVisualAntigravityFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .closeDuringConstruction)
    }

    func testAgentsMapIdleVisualAntigravityLateFenceWithdrawal() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .closeAfterPromptProof)
    }

    func testAgentsMapIdleVisualSecondaryRootChangeDuringInputPreparation() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .changeRootAfterAugmentation)
    }

    func testAgentsMapIdleVisualClaudeDefiniteNoWrite() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .claudeDefiniteNoWrite)
    }

    func testAgentsMapIdleVisualClaudeUnconfirmedWrite() async throws {
        try await assertAgentsMapIdleDispatch(agent: .claudeCode, scenario: .claudeUnconfirmedWrite)
    }

    func testAgentsMapIdleVisualAntigravityFastPostWriteFailureStillDispatches() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .acpFastPostWriteFailure)
    }

    func testAgentsMapIdleVisualAntigravityPartialWriteReportsOutcomeUnknown() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .acpPartialWrite)
    }

    func testAgentsMapIdleVisualAntigravityPreWriteTransportFailureReportsDispatchFailed() async throws {
        try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .acpPreWriteTransportFailure)
    }

    func testAgentsMapIdleVisualAntigravityDispatchesOnPromptWriteWhileTurnHeld() async throws {
        for metadata in [
            AgentExternalInputMetadata(origin: .agentsMap, clientLabel: "Agents Map"),
            AgentExternalInputMetadata(origin: .externalClient, clientLabel: "Launcher", context: "reference <x>")
        ] {
            try await assertAgentsMapIdleDispatch(agent: .antigravity, scenario: .heldACPTurn, metadata: metadata)
        }
    }

    func testAgentsMapIdleVisualAntigravityReusedSessionDispatchesOnPromptWriteWhileTurnHeld() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let log = directory.appendingPathComponent("rpc.jsonl")
        let gate = try AgentSessionLinkACPResponseGate(directory: directory)
        defer { gate.release() }
        let gatesJSON = try XCTUnwrap(String(
            data: JSONSerialization.data(withJSONObject: ["Second long turn": gate.path]),
            encoding: .utf8
        ))
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .antigravity,
            commandPath: script.path,
            environment: [
                "ACP_RPC_LOG": log.path,
                "ACP_HOLD_METHOD": "session/prompt",
                "ACP_RESPONSE_GATES_JSON": gatesJSON
            ]
        )
        let fixture = try await makeFixture(acpProvider: provider, claudeSupportsPhysicalSend: false)
        fixture.session.selectedAgent = .antigravity
        await syncTabSessionSnapshot(fixture.viewModel, session: fixture.session)
        let model = fixture.viewModel
        let runService = await model.test_initializeRunService(connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
        }, expectedPIDPolicyArmer: { _ in true })
        let residentTarget = try await model.mcpResidentTarget(sessionID: fixture.sessionID, requiringLoadedState: true)
        let resident = try XCTUnwrap(residentTarget)
        let residentWriter = await model.agentsMapResidentWriter(resident)
        let writer = try XCTUnwrap(residentWriter)
        let endpoint = resident.endpoint
        let incarnation = try AgentsMapDirectSend.Target(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, appEpoch: UUID(),
            persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration
        )
        let firstID = UUID()
        let firstReply = await model.agentsMapSubmitResidentTask(
            resident, incarnation: incarnation, requestID: firstID, text: "First quick turn",
            writer: writer, windowIsCurrent: { true }
        )
        guard case let .receipt(_, firstStatus, true, true, true, _, _, nil) = firstReply else {
            return XCTFail("Expected first turn to dispatch cleanly, got \(firstReply)")
        }
        XCTAssertEqual(firstStatus, .sent)
        // Run ownership clears before terminal publication finishes. A second send is still busy during that gap.
        try await AsyncTestWait.waitUntil("First Antigravity turn completed and released run ownership", timeout: 4) {
            fixture.session.runState == .completed
                && fixture.session.activeRunOwnership == nil
                && fixture.session.agentTask == nil
                && !fixture.session.terminalCommitInProgress
        }
        let reusedController = try XCTUnwrap(fixture.session.acpController)

        let secondID = UUID()
        let secondReply = try await awaitHeldACPDirectSend(gate: gate, session: fixture.session) {
            await model.agentsMapSubmitResidentTask(
                resident, incarnation: incarnation, requestID: secondID, text: "Second long turn",
                writer: writer, windowIsCurrent: { true }
            )
        }
        guard case let .receipt(id, status, accepted, persisted, dispatched, itemID, target, reason) = secondReply else {
            return XCTFail("Expected second receipt")
        }
        XCTAssertEqual(id, secondID)
        XCTAssertEqual(status, .sent)
        XCTAssertTrue(accepted)
        XCTAssertTrue(persisted)
        XCTAssertTrue(dispatched)
        XCTAssertEqual(target, incarnation)
        XCTAssertNil(reason)
        XCTAssertEqual(itemID, fixture.session.items.last { $0.kind == .user }?.id.uuidString)
        XCTAssertTrue(fixture.session.acpController === reusedController, "Turn 2 should reuse the live ACP controller")
        try await AsyncTestWait.waitUntil("Second Antigravity turn completed", timeout: 4) {
            fixture.session.runState == .completed
                && fixture.session.activeRunOwnership == nil
                && fixture.session.agentTask == nil
                && !fixture.session.terminalCommitInProgress
        }
        await runService.cancelRun(tabID: fixture.tabID, session: fixture.session, completion: .terminalTeardownCompleted)
        await reusedController.shutdown()
    }

    private func awaitHeldACPDirectSend(
        gate: AgentSessionLinkACPResponseGate,
        session: AgentTabSession,
        submit: @escaping @AgentSessionActor () async -> AgentsMapDirectSend.Response
    ) async throws -> AgentsMapDirectSend.Response {
        var settledReply: AgentsMapDirectSend.Response?
        let submission = Task { @AgentSessionActor in
            let reply = await submit()
            settledReply = reply
            return reply
        }
        do {
            try await gate.waitUntilEntered()
            try await AsyncTestWait.waitUntil("ACP direct send settled while session/prompt was held", timeout: 4) {
                settledReply != nil
            }
            XCTAssertTrue(session.runState.isActive, "ACP direct send must settle while session/prompt is still held open")
            gate.release()
            return await submission.value
        } catch {
            gate.release()
            _ = await submission.value
            throw error
        }
    }

    func testExternalClientIdleVisualDispatchAcrossProviders() async throws {
        for agent in [AgentProviderKind.claudeCode, .codexExec, .antigravity] {
            try await assertAgentsMapIdleDispatch(agent: agent, scenario: .dispatch, metadata: .init(origin: .externalClient, clientLabel: "Launcher", context: "reference <x>"))
        }
    }

    private enum VisualDispatchScenario {
        case dispatch, closeDuringConstruction, closeAfterPromptProof, changeRootAfterAugmentation
        case claudeDefiniteNoWrite, claudeUnconfirmedWrite
        case acpFastPostWriteFailure, acpPartialWrite, acpPreWriteTransportFailure, heldACPTurn

        var expectedDispatch: Bool {
            self == .dispatch || self == .heldACPTurn || self == .acpFastPostWriteFailure
        }

        var expectedWrite: Bool {
            expectedDispatch || self == .claudeUnconfirmedWrite
        }

        var expectedAmbiguous: Bool {
            self == .claudeUnconfirmedWrite || self == .acpPartialWrite
        }

        var expectedReason: AgentsMapDirectSend.Reason? {
            if expectedDispatch { return nil }
            if expectedAmbiguous { return .init(.outcomeUnknown, acceptanceUnknown: true) }
            return .init(.dispatchFailed)
        }
    }

    private func assertAgentsMapIdleDispatch(
        agent: AgentProviderKind,
        scenario: VisualDispatchScenario,
        metadata: AgentExternalInputMetadata = .init(origin: .agentsMap, clientLabel: "Agents Map")
    ) async throws {
        let provider: AgentSessionLinkCapturingACPProvider?
        var rpcLog: URL?
        var gate: AgentSessionLinkACPResponseGate?
        if agent == .antigravity {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            addTeardownBlock { try FileManager.default.removeItem(at: directory) }
            let script = try AgentSessionLinkACPServerScript.write(to: directory)
            let log = directory.appendingPathComponent("rpc.jsonl")
            rpcLog = log
            var environment = ["ACP_RPC_LOG": log.path]
            if scenario == .acpFastPostWriteFailure { environment["ACP_FAIL_METHOD"] = "session/prompt" }
            if scenario == .acpPartialWrite { environment["ACP_DROP_PROMPT_AFTER_PARTIAL_READ"] = "1" }
            if scenario == .acpPreWriteTransportFailure {
                environment["ACP_ADVERTISE_DEFAULT_MODE"] = "1"
                environment["ACP_CLOSE_STDIN_ON_NEW"] = "1"
            }
            if scenario == .heldACPTurn {
                let responseGate = try AgentSessionLinkACPResponseGate(directory: directory)
                gate = responseGate
                environment["ACP_HOLD_METHOD"] = "session/prompt"
                environment["ACP_RESPONSE_GATE"] = responseGate.path
            }
            provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: script.path, environment: environment)
        } else { provider = nil }
        defer { gate?.release() }
        let claudeFailure: NativeAgentRuntimeControllerError? = switch scenario {
        case .claudeDefiniteNoWrite: .configurationNotCurrent
        case .claudeUnconfirmedWrite: .inputWriteFailed("injected ambiguous write")
        default: nil
        }
        let fixture = try await makeFixture(acpProvider: provider, claudeSendFailure: claudeFailure, claudeSupportsPhysicalSend: agent == .claudeCode)
        fixture.session.selectedAgent = agent
        if scenario == .acpPreWriteTransportFailure {
            fixture.session.permissionProfile = .providerOverride(.antigravity(.default))
        }
        await syncTabSessionSnapshot(fixture.viewModel, session: fixture.session)
        let model = fixture.viewModel
        // The real run service still owns startup and dispatch. Supply the fake MCP transport's
        // routing acknowledgement and PID-policy arming, not an override of run acceptance.
        let runService = await model.test_initializeRunService(connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
        }, expectedPIDPolicyArmer: { _ in true })
        let residentTarget = try await model.mcpResidentTarget(sessionID: fixture.sessionID, requiringLoadedState: true)
        let resident = try XCTUnwrap(residentTarget)
        let residentWriter = await model.agentsMapResidentWriter(resident)
        let writer = try XCTUnwrap(residentWriter)
        let endpoint = resident.endpoint
        if agent == .claudeCode {
            let connectionID = UUID()
            model.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, windowID, tabID in
                guard windowID == endpoint.windowID, tabID == endpoint.tabID else { return nil }
                return .init(
                    runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                    routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                )
            }
            model.test_linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { token, tabID in
                token.connectionID == connectionID && tabID == endpoint.tabID
            }
        }
        let incarnation = try AgentsMapDirectSend.Target(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, appEpoch: UUID(),
            persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration
        )
        let windowCurrentLock = NSLock()
        var windowCurrent = true
        var driftReached = false
        if scenario == .closeAfterPromptProof {
            runService.testAtACPStartupBoundary = { boundary in
                if boundary == .providerInputProved {
                    driftReached = true
                    windowCurrentLock.withLock { windowCurrent = false }
                }
            }
        }
        if scenario == .changeRootAfterAugmentation {
            let primary = FileManager.default.currentDirectoryPath
            let secondary = try XCTUnwrap(rpcLog?.deletingLastPathComponent().path)
            let index = try await MainActor.run {
                let index = try XCTUnwrap(fixture.manager.workspaces.firstIndex { $0.id == fixture.workspaceID })
                fixture.manager.workspaces[index].repoPaths = [primary, secondary]
                XCTAssertEqual(fixture.manager.activeWorkspace?.repoPaths, [primary, secondary])
                return index
            }
            await model.test_syncWorkspaceInputsToRuntime()
            model.test_linkExecution.commands.input.test_afterProviderInputAugmentation = {
                driftReached = true
                await MainActor.run {
                    fixture.manager.workspaces[index].repoPaths = [primary]
                    XCTAssertEqual(fixture.manager.activeWorkspace?.repoPaths, [primary])
                    XCTAssertEqual(fixture.manager.activeWorkspaceID, fixture.workspaceID)
                }
                await model.test_syncWorkspaceInputsToRuntime()
                XCTAssertTrue(writer.isCurrent)
            }
        }
        defer {
            runService.testAtACPStartupBoundary = nil
            model.test_linkExecution.commands.input.test_afterProviderInputAugmentation = nil
        }
        let requestID = UUID()
        let text = scenario == .acpPartialWrite ? String(repeating: "x", count: 256 * 1024) : "Run the test"
        let submitDirect: @AgentSessionActor () async -> AgentsMapDirectSend.Response = {
            await model.agentsMapSubmitResidentTask(
                resident, incarnation: incarnation, requestID: requestID, text: text, writer: writer, externalInputMetadata: metadata,
                windowIsCurrent: {
                    let isCurrent = windowCurrentLock.withLock { windowCurrent }
                    return isCurrent && (scenario != .closeDuringConstruction || !fixture.events.contains(.providerControllerCreated))
                }
            )
        }
        let reply: AgentsMapDirectSend.Response = if let gate {
            try await awaitHeldACPDirectSend(gate: gate, session: fixture.session, submit: submitDirect)
        } else {
            await submitDirect()
        }
        guard case let .receipt(id, status, accepted, persisted, dispatched, itemID, target, reason) = reply else {
            return XCTFail("Expected receipt")
        }
        XCTAssertEqual(id, requestID)
        XCTAssertEqual(status, scenario.expectedDispatch ? .sent : .error, "\(fixture.session.items.filter { $0.kind == .error }.map(\.text))")
        XCTAssertTrue(accepted)
        XCTAssertTrue(persisted)
        XCTAssertEqual(dispatched, scenario.expectedDispatch)
        XCTAssertEqual(target, incarnation)
        XCTAssertEqual(reason, scenario.expectedReason)
        let row = try XCTUnwrap(fixture.session.items.last { $0.kind == .user })
        XCTAssertEqual(itemID, row.id.uuidString)
        XCTAssertEqual(row.text, text)
        XCTAssertEqual(row.externalInputMetadata, metadata)
        XCTAssertNil(row.userInputOrigin)
        if scenario.expectedDispatch {
            XCTAssertTrue(row.dispatchedProviderText?.contains(AgentModeViewModel.externalClientMessageFrame(text, context: metadata.context)) == true)
        }
        XCTAssertEqual(fixture.events.contains(.providerControllerCreated), scenario != .changeRootAfterAugmentation)
        if scenario == .closeAfterPromptProof || scenario == .changeRootAfterAugmentation { XCTAssertTrue(driftReached) }
        XCTAssertTrue(fixture.events.saveHappenedBeforeProviderStart())
        if scenario.expectedWrite, gate == nil, rpcLog != nil {
            await fixture.session.agentTask?.value
        }
        let sends: Int
        if let rpcLog {
            let trace = (try? String(contentsOf: rpcLog, encoding: .utf8)) ?? ""
            let requestMethods: [String] = trace.split(separator: "\n").compactMap { line in
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      object["direction"] as? String == "request", let request = object["payload"] as? [String: Any] else { return nil }
                return request["method"] as? String
            }
            if scenario == .acpPreWriteTransportFailure {
                XCTAssertTrue(requestMethods.contains("session/new"), "Bootstrap should finish before the zero-byte EPIPE on session/prompt")
                XCTAssertFalse(requestMethods.contains("session/set_config_option"))
            }
            sends = requestMethods.count { $0 == "session/prompt" }
        } else if agent == .codexExec {
            sends = fixture.codexEvents.events.count(where: { $0 == "codex:send" })
        } else {
            sends = fixture.events.count(.providerMessageSent)
        }
        XCTAssertEqual(sends, scenario.expectedWrite ? 1 : 0)
        if agent == .claudeCode {
            XCTAssertEqual(fixture.events.contains(.providerSendEntered), scenario != .closeDuringConstruction)
        }
        await runService.cancelRun(tabID: fixture.tabID, session: fixture.session, completion: .terminalTeardownCompleted)
    }

    func testDirectManagedHostPersistenceBoundarySurvivesRollbackAndCannotReopenSealedOwner() async throws {
        for afterSeal in [false, true] {
            let f = try await makeFixture(saverBehavior: .failFirst)
            let owner = f.session.beginRunAttempt(source: "direct-host-terminal-window")
            f.session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
            if afterSeal {
                f.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
            }
            let before = f.session.quietLedger.facts
            let rawTarget = await MainActor.run { f.viewModel.makeComposerSubmitTarget(tabID: f.tabID, session: f.session) }
            let target = try XCTUnwrap(rawTarget)
            let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "")
            guard case let .claimed(claim) = await f.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
                return XCTFail("Expected direct-host claim")
            }
            // Same persistence/start seam used by managed-host submissions, without fabricated link authority.
            let outcome = await f.viewModel.test_linkExecution.persistAndStartNoncomposerTurn(
                session: f.session, tabID: f.tabID, workspaceID: f.workspaceID, claim: claim,
                displayText: "programmatic task", providerMessage: "programmatic task", workflow: nil,
                attribution: nil, stopFence: AgentRunStartStopFence(session: f.session), dispatchIsCurrent: { true }
            )
            guard case .blocked = outcome else { return XCTFail("Expected persistence rollback") }
            XCTAssertFalse(f.session.items.contains { $0.kind == .user })
            XCTAssertFalse(f.events.contains(.providerControllerCreated))
            if afterSeal {
                XCTAssertEqual(f.session.quietLedger.facts, before)
                XCTAssertEqual(before?.ordinaryThrough, 1, "A routine origin without an accepted declaration seals ordinary")
            } else {
                XCTAssertNil(f.session.quietLedger.candidateStartKey(owner: owner))
                f.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
                XCTAssertEqual(f.session.quietLedger.facts?.ordinaryThrough, 1)
            }
        }
    }

    func testReadOnlySubscriptionRefusesLinkedSendBeforeTranscriptMutation() async throws {
        for changesDuringAuthorization in [false, true] {
            let fixture = try await makeFixture()
            if !changesDuringAuthorization { fixture.session.subscriptionAccountBinding = .detached }
            var authorizationCount = 0
            let outcome = await send(fixture, commit: {
                authorizationCount += 1
                if changesDuringAuthorization { fixture.session.subscriptionAccountBinding = .detached }
                return .committed
            })
            XCTAssertEqual(outcome, .blocked(.targetSubscriptionReadOnly))
            XCTAssertEqual(authorizationCount, changesDuringAuthorization ? 1 : 0)
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            XCTAssertFalse(fixture.events.contains(.save))
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }
    }

    func testDeliversAttributedRowDurablyBeforeProviderStart() async throws {
        let fixture = try await makeFixture()
        let request = makeRequest()

        let outcome = await send(fixture, request: request)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)

        let userRows = fixture.session.items.filter { $0.kind == .user }
        XCTAssertEqual(userRows.count, 1)
        let row = try XCTUnwrap(userRows.first)
        XCTAssertEqual(row.id, delivery.targetItemID)
        XCTAssertEqual(row.text, request.message, "The row stores the raw message, not the envelope.")
        XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, request.observerSessionID)
        XCTAssertEqual(row.crossSessionAttribution?.linkID, request.linkID)
        XCTAssertEqual(row.crossSessionAttribution?.sourceName, "Planning")
        XCTAssertEqual(row.dispatchedProviderText, AgentSessionLinkMessageEnvelope.render(
            sourceSessionID: request.observerSessionID, sourceName: request.observerDisplayName,
            linkID: request.linkID, linkGeneration: request.linkGeneration,
            message: request.message, framing: .coordination
        ))

        // Persistence is the delivery linearization point: the durable payload already contained the
        // attributed row, and it committed before the provider controller was ever created.
        XCTAssertTrue(
            fixture.events.savedItemsContainAttributedRow(id: row.id),
            "The attributed row must be inside the durable payload, not saved afterwards"
        )
        XCTAssertTrue(
            fixture.events.saveHappenedBeforeProviderStart(),
            "Provider start must never precede durable persistence"
        )
    }

    /// Delivery needs no proof about the caller's own turn, and the row it commits is still
    /// structurally attributed to the exact granted observer.
    ///
    /// The user's direct grant is the delegation, so the same request that would once have been
    /// refused as "not started by your own user" now commits — while attribution, which is what stops
    /// an observer from speaking as the target's user, is unchanged.
    func testDeliveryNeedsNoLocalTurnProofAndStaysStructurallyAttributed() async throws {
        let fixture = try await makeFixture()
        let request = AgentSessionLinkSendRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Planning",
            message: "ping back",
            workflow: nil
        )

        let outcome = await send(fixture, request: request)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a durable delivery, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(row.text, "ping back")
        XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, request.observerSessionID)
        XCTAssertEqual(row.crossSessionAttribution?.linkID, request.linkID)
        XCTAssertTrue(fixture.events.savedItemsContainAttributedRow(id: row.id))
    }

    /// Regression for the non-Codex reporting gap: `AgentModeRunComposition.startRun` returns `nil` for
    /// both success and pre-start failure on Claude/ACP/headless, so an unresolvable execution
    /// workspace used to be reported to the observer as `run_started`.
    func testNonCodexPreProviderStartFailureReportsRunStartFailed() async throws {
        let fixture = try await makeFixture()
        fixture.session.worktreeBindings = [
            AgentSessionWorktreeBinding(
                id: UUID().uuidString,
                repositoryID: "repo",
                repoKey: "repo",
                logicalRootPath: FileManager.default.currentDirectoryPath,
                worktreeID: "missing",
                worktreeRootPath: "/var/empty/repoprompt-missing-worktree-\(UUID().uuidString)",
                source: "test"
            )
        ]

        let outcome = await send(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }
        XCTAssertEqual(
            delivery.deliveryState,
            .runStartFailed,
            "A non-Codex run rejected before provider startup must not be reported as started"
        )
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "No provider should have been created"
        )
        XCTAssertEqual(
            fixture.session.items.count(where: { $0.kind == .user }),
            1,
            "The durably accepted row is preserved after a start failure"
        )
    }

    // MARK: - Non-consumption of next-local-composer state

    func testLeavesWorkflowInterviewAndPendingHandoffUntouched() async throws {
        let fixture = try await makeFixture()
        let workflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Review",
            iconName: "checkmark",
            template: "<workflow>{{input}}</workflow>"
        )
        fixture.session.selectedWorkflow = workflow
        await MainActor.run {
            fixture.viewModel.selectedWorkflow = workflow
            fixture.viewModel.interviewFirst = true
        }
        fixture.session.pendingHandoff = AgentModeViewModel.PendingHandoffState(
            payload: "<forked_session>prior context</forked_session>",
            createdAt: Date(timeIntervalSince1970: 10),
            sourceItemID: UUID(),
            defersProviderLockUntilSend: true,
            isStagedForSend: false
        )
        let handoffBefore = fixture.session.pendingHandoff

        // A leading slash would be a skill invocation in a local composer send.
        let request = makeRequest(message: "/deploy staging now")
        let outcome = await send(fixture, request: request)

        guard case .delivered = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }

        XCTAssertEqual(
            fixture.session.selectedWorkflow,
            workflow,
            "A cross-session send must not consume the target's staged Workflow"
        )
        let interviewFirst = await MainActor.run { fixture.viewModel.interviewFirst }
        XCTAssertTrue(
            interviewFirst,
            "A cross-session send must not consume the target's Interview toggle"
        )
        XCTAssertEqual(
            fixture.session.pendingHandoff,
            handoffBefore,
            "The staged handoff belongs to the target's next local send: not prepended, not staged, not cleared"
        )
        XCTAssertFalse(fixture.session.pendingHandoff.isStagedForSend)
        XCTAssertTrue(fixture.session.pendingHandoff.defersProviderLockUntilSend)

        let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(
            row.text,
            "/deploy staging now",
            "The row is the raw message: no workflow wrapper, no interview block, no slash expansion"
        )
        XCTAssertNil(row.workflow, "A cross-session row must not be badged with the target's workflow")
    }

    /// A per-message workflow is applied to the provider payload and to nothing else.
    ///
    /// The target's composer selection is not saved-and-restored around the send — it is never read
    /// or written at all, which is what makes preservation structural rather than a cleanup step a
    /// failure path could skip.
    func testPerMessageWorkflowWrapsTheEnvelopeWithoutBecomingComposerState() async throws {
        let fixture = try await makeFixture()
        let targetOwnWorkflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Target choice",
            iconName: "checkmark",
            template: "TARGET-TEMPLATE $ARGUMENTS"
        )
        fixture.session.selectedWorkflow = targetOwnWorkflow
        await MainActor.run { fixture.viewModel.selectedWorkflow = targetOwnWorkflow }

        let override = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Sender choice",
            iconName: "wand.and.stars",
            template: "OVERRIDE-PREFIX\n$ARGUMENTS\nOVERRIDE-SUFFIX"
        )
        let request = makeRequest(message: "Please rerun the failing test.", workflow: override)

        let outcome = await send(fixture, request: request)

        guard case .delivered = outcome else {
            return XCTFail("Expected a delivered outcome, got \(outcome)")
        }
        XCTAssertEqual(
            fixture.session.selectedWorkflow,
            targetOwnWorkflow,
            "A one-shot workflow must not replace what the target's own user selected"
        )
        let vmSelectedWorkflow = await MainActor.run { fixture.viewModel.selectedWorkflow }
        XCTAssertEqual(vmSelectedWorkflow, targetOwnWorkflow)

        let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
        XCTAssertEqual(row.text, request.message, "The row still stores the raw message")
        XCTAssertFalse(
            row.text.contains("OVERRIDE-PREFIX"),
            "The workflow belongs to the provider payload, not to the stored transcript text"
        )
        XCTAssertEqual(
            row.workflow,
            override,
            "The attributed row is badged with the workflow this turn actually ran under"
        )
    }

    // MARK: - Races and refusals

    func testWorkflowWithdrawalBeforeRowAndDuringSave() async throws {
        let (tools, wasEnabled) = await MainActor.run {
            let tools = ToolAvailabilityStore.shared
            return (tools, tools.isEnabled("git"))
        }
        await tools.toggle("git", enabled: true)
        addTeardownBlock { await tools.toggle("git", enabled: wasEnabled) }
        for duringSave in [false, true] {
            let fixture = try await makeFixture()
            await tools.toggle("git", enabled: true)
            let request = makeRequest(workflow: AgentWorkflow.review.definition)
            if duringSave {
                let persistence = fixture.viewModel.test_persistence
                let saver = persistence.saver
                persistence.saver = { payload, workspace, count in
                    let url = try await saver(payload, workspace, count)
                    await tools.toggle("git", enabled: false)
                    return url
                }
            }
            let result = await send(fixture, request: request, commit: {
                if !duringSave { await tools.toggle("git", enabled: false) }
                return .committed
            })
            if duringSave {
                guard case let .delivered(delivery) = result else { return XCTFail("Expected a durable receipt, got \(result)") }
                XCTAssertEqual(delivery.deliveryState, .persisted)
                XCTAssertTrue(fixture.events.savedItemsContainAttributedRow(id: delivery.targetItemID))
            } else {
                XCTAssertEqual(result, .blocked(.workflowUnavailable))
                XCTAssertTrue(fixture.session.items.isEmpty)
            }
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
        }
    }

    func testLosingTheLocalComposerClaimRefusesWithoutMutating() async throws {
        let fixture = try await makeFixture()
        let rawTarget = await MainActor.run {
            fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: fixture.session)
        }
        let target = try XCTUnwrap(rawTarget)
        let localAttempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: "local user text"
        )
        guard case .claimed = await fixture.viewModel.claimComposerSubmitAttempt(
            localAttempt,
            requireActiveTabOwnership: false
        ) else {
            return XCTFail("Expected the local submit to win the claim")
        }

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.targetNotIdle))
        XCTAssertTrue(fixture.session.items.isEmpty, "A lost claim must mutate nothing")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testPersistenceFailureRollsBackTheStagedRowAndStartsNoRun() async throws {
        // The delivery flush fails and the compensating rollback flush succeeds, so the durable copy
        // provably does not contain the row and the key is safe to retry.
        let fixture = try await makeFixture(saverBehavior: .failFirst)

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceFailed))
        XCTAssertTrue(
            fixture.session.items.isEmpty,
            "A failed durable commit must roll the staged row back out of the transcript"
        )
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "Persistence failure must start no provider turn"
        )
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt, "The composer claim must be released")
    }

    /// Regression: an unconfirmable rollback must not report a plain retryable persistence failure.
    ///
    /// The failed delivery flush may already have written the row. If the compensating flush also
    /// fails, the durable state is unknown, and reporting `persistence_failed` would release the
    /// idempotency key for a retry that could produce a second copy of the same logical message.
    func testUnconfirmableRollbackReportsAnIndeterminateOutcomeRatherThanARetryableFailure()
        async throws
    {
        let fixture = try await makeFixture(saverBehavior: .fail)

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
        XCTAssertFalse(
            AgentSessionLinkSendFailure.persistenceIndeterminate.isRetryable,
            "An indeterminate durable outcome must never be advertised as retryable"
        )
        XCTAssertTrue(
            AgentSessionLinkSendFailure.persistenceIndeterminate.isDeliveryIndeterminate
        )
        XCTAssertTrue(
            fixture.session.items.isEmpty,
            "The in-memory rollback still runs even when it cannot be durably confirmed"
        )
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    func testCommittedQueuedDrainCannotDispatchAfterUserStopGenerationAdvances() async throws {
        let fixture = try await makeFixture()
        var request = makeRequest(message: "committed queue entry")
        request.startStopFence = AgentRunStartStopFence(session: fixture.session)
        fixture.driftHook.duringDeliveryFlush = {
            // The queued entry crossed its commit cutoff, so Stop cannot withdraw it.
            fixture.session.stopState.invalidateScheduledStarts()
        }
        let outcome = await send(fixture, request: request)
        guard case let .delivered(delivery) = outcome else {
            return XCTFail("expected durable-only delivery, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    /// Internal lifecycle cancellations (instruction timeout, location change, runtime shutdown)
    /// fence the target's own deferred starts but never withdraw an overseer's queued send.
    func testQueuedSendSurvivesInternalLifecycleCancellations() async throws {
        let fixture = try await makeFixture()
        var request = makeRequest(message: "queued before an internal cancellation")
        let queuedFence = AgentRunStartStopFence(session: fixture.session)
        request.startStopFence = queuedFence
        await fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .userStop, origin: .internalLifecycle
        )
        await fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .executionLocationChange, origin: .explicitStop
        )
        await fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .runtimeShutdown, origin: .internalLifecycle
        )
        XCTAssertFalse(queuedFence.permitsStart(of: fixture.session), "deferred starts stay fenced")
        XCTAssertTrue(queuedFence.permitsQueuedDelivery(to: fixture.session))

        let outcome = await send(fixture, request: request)
        guard case let .delivered(delivery) = outcome else {
            return XCTFail("expected delivery after a non-Stop cancellation, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
    }

    func testQueuedSendIsWithdrawnAfterExplicitStop() async throws {
        let fixture = try await makeFixture()
        var request = makeRequest(message: "queued before the user pressed Stop")
        request.startStopFence = AgentRunStartStopFence(session: fixture.session)
        await fixture.viewModel.prepareAgentRunCancellation(
            session: fixture.session, intent: .userStop, origin: .explicitStop
        )

        let outcome = await send(fixture, request: request)
        guard case .blocked(.targetStopped) = outcome else {
            return XCTFail("expected target_stopped after an explicit Stop, got \(outcome)")
        }
        XCTAssertTrue(fixture.session.items.filter { $0.kind == .user }.isEmpty)
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testEndpointDriftAfterTheCommitFenceAbortsBeforeMutating() async throws {
        let fixture = try await makeFixture()

        let outcome = await send(fixture, commit: { [fixture] in
            // Rebind the runtime writer, not merely its sidebar projection, while the fence waits.
            let rebound = await fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
            )
            XCTAssertNotNil(rebound)
            return .committed
        })

        XCTAssertEqual(outcome, .blocked(.endpointPostSession))
        XCTAssertTrue(fixture.session.items.isEmpty, "A drifted endpoint must never receive the row")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    /// Regression: the delivery flush awaits, so the admitted target must be re-proven after it.
    ///
    /// `startAgentRun(tabID:)` acts on whatever occupies the tab *now*. An in-place rebind during the
    /// flush left the previously admitted facts unchecked, so the observer's turn could be dispatched
    /// against a replacement binding the grant never covered. Writer loss also prevents a qualified
    /// save acknowledgement or compensating mutation of the successor: report uncertainty, retain
    /// the staged row and withhold provider start.
    func testWriterDriftDuringTheDeliveryFlushRetainsTheRowWithoutAcknowledgingOrStarting() async throws {
        let fixture = try await makeFixture()
        fixture.driftHook.duringDeliveryFlush = { [fixture] in
            let rebound = await fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: fixture.session, updateWorkspaceMetadata: true
            )
            XCTAssertNotNil(rebound)
        }

        let outcome = await send(fixture)

        XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
        let row = try XCTUnwrap(fixture.session.items.first(where: { $0.kind == .user }))
        XCTAssertNotNil(row.crossSessionAttribution, "Writer loss must not compensate against the replacement binding")
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "No provider turn may start against a binding that replaced the admitted one"
        )
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt, "The composer claim must be released")
        XCTAssertNil(
            row.dispatchedProviderText,
            "An unacknowledged row must never be handed to the provider"
        )
    }

    func testDeliveryQueuedBehindSaveKeepsItsOriginalWriter() async throws {
        for drift in ["reacquired", "replacement", "retiring"] {
            let fixture = try await makeFixture()
            let runtime = fixture.viewModel.test_linkExecution
            let command = try XCTUnwrap(runtime.admit(fixture.candidate))
            let scope = command.writer.scope
            let persistence = scope.persistence
            let staged = expectation(description: "attributed row staged before required-save queue wait")
            var observedRow = false
            let attachment = scope.presentation.attach(fixture.session, sink: .init(
                activityChanged: { _, _ in }, refresh: { _, _, _ in },
                turnComplete: { _ in }, turnFailed: { _, _ in }, binding: { session in
                    if !observedRow, session.items.contains(where: { $0.crossSessionAttribution != nil }) {
                        observedRow = true
                        staged.fulfill()
                    }
                }
            ))
            XCTAssertTrue(persistence.queue.begin(sessionID: fixture.sessionID))
            var ownsQueueSlot = true
            var successor: AgentTabSession?
            let delivery = Task { await self.send(fixture) }
            defer {
                if ownsQueueSlot { _ = persistence.queue.finish(sessionID: fixture.sessionID) }
                delivery.cancel()
                fixture.session.saveDebounceTask?.cancel()
                successor?.saveDebounceTask?.cancel()
                scope.presentation.detach(attachment)
            }
            await fulfillment(of: [staged], timeout: 3)
            XCTAssertFalse(fixture.events.contains(.save))
            switch drift {
            case "reacquired":
                scope.replaceSessions([:])
                scope.replaceSessions([fixture.tabID: fixture.session])
            case "replacement":
                let next = scope.makeSession(tabID: fixture.tabID)
                try next.installPersistentSessionBinding(XCTUnwrap(fixture.session.persistentSessionBindingIdentity))
                next.recordRestorationAuthoritative(.persistedPayloadApplied)
                next.isDirty = false
                successor = next
                scope.replaceSessions([fixture.tabID: next])
            default:
                scope.beginRetirement()
            }
            XCTAssertFalse(command.isCurrent)
            XCTAssertEqual(command.writer.isCurrent, drift == "retiring")
            _ = persistence.queue.finish(sessionID: fixture.sessionID)
            ownsQueueSlot = false
            let outcome = await delivery.value
            if drift == "retiring" {
                guard case let .delivered(receipt) = outcome else { return XCTFail("An original retiring writer retains its final-write capability") }
                XCTAssertEqual(receipt.deliveryState, .persisted)
                XCTAssertEqual(fixture.events.count(.save), 1)
            } else {
                XCTAssertEqual(outcome, .blocked(.persistenceIndeterminate))
                XCTAssertFalse(fixture.events.contains(.save), "The waiting send must not persist through a replacement claim")
            }
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
            XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
            XCTAssertNotNil(fixture.session.items.first(where: { $0.crossSessionAttribution != nil }))
            if let successor {
                XCTAssertTrue(successor.items.isEmpty)
                XCTAssertFalse(successor.isDirty)
            }
        }
    }

    // MARK: - Host-backed liveness across the committed send

    /// Regression: an observer rebind/close between the commit fence and the transcript append must
    /// not produce a durable row or a provider dispatch.
    ///
    /// The request used to carry only the observer's session UUID and the transaction only ever
    /// revalidated the *target*, so nothing could notice the granted observer incarnation vanishing
    /// across the commit's suspension.
    func testObserverEndpointLossAfterTheCommitFenceDeliversNothing() async throws {
        let fixture = try await makeFixture()
        var observerIsLive = true

        let outcome = await send(
            fixture,
            liveness: {
                AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: observerIsLive,
                    targetEndpointIsLive: true,
                    targetWindowIsClosing: false
                )
            },
            commit: {
                // The observer rebinds or closes while the authority commit is in flight.
                observerIsLive = false
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointPostObserver))
        XCTAssertTrue(fixture.session.items.isEmpty, "no row may exist for a vanished observer")
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    func testEndpointSubreasonDistinguishesWindowRoutingFromProbeTeardown() async {
        let closingWindow = AgentSessionLinkSendLiveness(
            observerEndpointIsLive: true,
            targetEndpointIsLive: false,
            targetWindowIsClosing: true
        )
        XCTAssertEqual(AgentSessionLinkSendFailure.invalidated(closingWindow), .endpointWindow)
        XCTAssertEqual(
            AgentSessionLinkSendFailure.invalidated(closingWindow, postCommit: true),
            .endpointPostWindow
        )
        XCTAssertEqual(AgentSessionLinkSendFailure.invalidated(.unavailable), .endpointProbeHost)
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointHost.subreason, "host")
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointProbeHost.subreason, "probe_host")
    }

    func testUnavailableHostProbeAfterCommitDeliversNothing() async throws {
        let fixture = try await makeFixture()
        var hostAvailable = true

        let outcome = await send(
            fixture,
            liveness: { hostAvailable ? Self.liveLiveness : .unavailable },
            commit: {
                hostAvailable = false
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointProbeHost))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    func testClaimLostDuringCommitReportsClaimWithoutDelivering() async throws {
        let fixture = try await makeFixture()
        let outcome = await send(fixture, commit: { [fixture] in
            fixture.session.activeComposerSubmitAttempt = nil
            return .committed
        })
        XCTAssertEqual(outcome, .blocked(.endpointClaim))
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointClaim.wireResult, "endpoint_invalidated")
        XCTAssertEqual(AgentSessionLinkSendFailure.endpointClaim.subreason, "claim")
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    /// Regression: the target *window* entering its closing state must block before the append.
    ///
    /// The transaction runs on the target's view model, which cannot see its own window's teardown
    /// flag; it used to assert `isClosing: false` unconditionally.
    func testTargetWindowClosingAfterTheCommitFenceDeliversNothing() async throws {
        let fixture = try await makeFixture()
        var windowIsClosing = false

        let outcome = await send(
            fixture,
            liveness: {
                AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: true,
                    targetEndpointIsLive: !windowIsClosing,
                    targetWindowIsClosing: windowIsClosing
                )
            },
            commit: {
                windowIsClosing = true
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointPostWindow))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
    }

    /// A window already closing at admission is refused with no mutation at all.
    func testTargetWindowAlreadyClosingRefusesBeforeTheCommitFence() async throws {
        let fixture = try await makeFixture()
        var commitCalls = 0

        let outcome = await send(
            fixture,
            liveness: {
                AgentSessionLinkSendLiveness(
                    observerEndpointIsLive: true,
                    targetEndpointIsLive: false,
                    targetWindowIsClosing: true
                )
            },
            commit: {
                commitCalls += 1
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointWindow))
        XCTAssertEqual(commitCalls, 0, "a closing target window must not even consume the commit fence")
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
    }

    /// Regression: after the persistence await, endpoint/window liveness still gates provider start.
    ///
    /// The row is already durably the target's, so drift retains the delivery and withholds only the
    /// turn — rolling back here would contradict the linearization point.
    func testEndpointLossDuringTheDeliveryFlushRetainsTheRowButStartsNoProvider() async throws {
        let fixture = try await makeFixture()
        var observerIsLive = true
        fixture.driftHook.duringDeliveryFlush = { observerIsLive = false }

        let outcome = await send(fixture, liveness: {
            AgentSessionLinkSendLiveness(
                observerEndpointIsLive: observerIsLive,
                targetEndpointIsLive: true,
                targetWindowIsClosing: false
            )
        })

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected the durable delivery to be retained, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "no provider turn may start once an endpoint of the grant is gone"
        )
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    /// The exact granted observer incarnation travels with the request, not just its session UUID.
    func testRequestCarriesTheExactObserverIncarnation() async throws {
        let fixture = try await makeFixture()
        let request = makeRequest()

        XCTAssertEqual(request.observerEndpoint, Self.observerEndpoint)
        XCTAssertEqual(
            request.observerSessionID,
            Self.observerEndpoint.sessionID,
            "attribution stays session-scoped while the fences get the full identity"
        )

        let outcome = await send(fixture, request: request)
        guard case .delivered = outcome else { return XCTFail("expected delivery, got \(outcome)") }
        let attributed = try XCTUnwrap(fixture.session.items.first)
        XCTAssertEqual(
            attributed.crossSessionAttribution?.sourceSessionID,
            Self.observerEndpoint.sessionID
        )
    }

    func testRevocationAtTheCommitFenceLeavesTheTargetUntouched() async throws {
        let fixture = try await makeFixture()

        let outcome = await send(fixture, commit: { .linkRevoked })

        XCTAssertEqual(outcome, .blocked(.linkRevoked))
        XCTAssertTrue(fixture.session.items.isEmpty)
        XCTAssertFalse(fixture.events.contains(.save))
        XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        XCTAssertNil(fixture.session.activeComposerSubmitAttempt)
    }

    func testEnablingTurnLimitDuringDeliveryFlushWithholdsUncheckedProviderStart() async throws {
        let previousLimit = await MainActor.run {
            let previous = GlobalSettingsStore.shared.automaticLinkTurnLimit()
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(0, commit: false)
            return previous
        }
        addTeardownBlock {
            await MainActor.run {
                _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            }
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_installBacking(InMemoryAgentSessionLinkTurnBudgetBacking())
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_resetCachedState()
            }
        }

        let fixture = try await makeFixture()
        // Admitted while limit == 0 (no turn-budget debit), then user enables limit = 1 while
        // `flushSaveRequired` is awaiting -> durable row is kept, provider start MUST be withheld!
        fixture.driftHook.duringDeliveryFlush = {
            await MainActor.run { _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(1, commit: false) }
        }
        let outcome = await send(fixture, request: makeRequest())
        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected persisted-only delivery when limit enabled mid-flush, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "Unchecked send must not launch provider work after turn limit is enabled during flush"
        )
        XCTAssertFalse(fixture.events.contains(.providerMessageSent))
    }

    func testEnablingTurnLimitDuringAsyncProviderStartupWithholdsSend() async throws {
        let previousLimit = await MainActor.run {
            let previous = GlobalSettingsStore.shared.automaticLinkTurnLimit()
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(0, commit: false)
            return previous
        }
        addTeardownBlock {
            await MainActor.run {
                _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            }
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_installBacking(InMemoryAgentSessionLinkTurnBudgetBacking())
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_resetCachedState()
            }
        }

        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .antigravity,
            commandPath: "/usr/bin/false",
            environment: [:]
        )
        let fixture = try await makeFixture(acpProvider: provider)
        fixture.session.selectedAgent = .antigravity
        var augmentationReached = false
        fixture.viewModel.test_linkExecution.commands.input.test_afterProviderInputAugmentation = {
            augmentationReached = true
            // Limit enabled AFTER persistence flush, during async provider startup preparation.
            await MainActor.run { _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(1, commit: false) }
        }
        defer { fixture.viewModel.test_linkExecution.commands.input.test_afterProviderInputAugmentation = nil }

        let outcome = await send(fixture, request: makeRequest())
        XCTAssertTrue(augmentationReached)
        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected persisted-only delivery when limit enabled during async startup, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .persisted)
        XCTAssertFalse(
            fixture.events.contains(.providerControllerCreated),
            "Unchecked send must not launch provider work after turn limit is enabled during async startup"
        )
        XCTAssertFalse(fixture.events.contains(.providerMessageSent))
    }

    func testUnpaidDirectSendClassifiesNewlyEnabledPolicyAndStorageUnavailableAccurately() async throws {
        let previousLimit = await MainActor.run {
            let previous = GlobalSettingsStore.shared.automaticLinkTurnLimit()
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(0, commit: false)
            return previous
        }
        addTeardownBlock {
            await MainActor.run {
                _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            }
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_installBacking(InMemoryAgentSessionLinkTurnBudgetBacking())
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_resetCachedState()
            }
        }

        // 1. Newly enabled limit with unheld pair -> retryable `.targetBusy`, NOT false `.turnBudgetExhausted`.
        let fixture1 = try await makeFixture()
        let newlyEnabled = await send(fixture1, request: makeRequest(), commit: {
            await MainActor.run { _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(5, commit: false) }
            return .committed
        })
        XCTAssertEqual(newlyEnabled, .blocked(.targetBusy))
        XCTAssertTrue(fixture1.session.items.isEmpty)

        // 2. Storage unavailable while limit is enabled -> `.turnBudgetUnavailable`, NOT `.turnBudgetExhausted`.
        await MainActor.run { _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(0, commit: false) }
        let brokenBacking = InMemoryAgentSessionLinkTurnBudgetBacking()
        brokenBacking.setInjectedError(OverseerTurnUsageError.incompatibleSchema)
        let coordinator = AgentSessionLinkRuntimeBridge.shared.turnBudget
        coordinator.test_installBacking(brokenBacking)
        let fixture2 = try await makeFixture()
        let pair2 = try XCTUnwrap(DomainAgentSessionLinkPairKey(Self.observerEndpoint.sessionID, fixture2.candidate.sessionID))
        let unavailable = await send(fixture2, request: makeRequest(), commit: {
            await MainActor.run { _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(2, commit: false) }
            _ = await coordinator.checkCapacityBeforeCutoff(pair: pair2)
            return .committed
        })
        XCTAssertEqual(unavailable, .blocked(.turnBudgetUnavailable))
        XCTAssertTrue(fixture2.session.items.isEmpty)
    }

    /// Holds a run at its routing lease when `hold` is given; otherwise it is routed at once.
    @discardableResult
    private func installRoutedClaudeRunService(_ fixture: Fixture, hold: TestReleaseFence? = nil) async -> AgentModeRunService {
        let runService = await fixture.viewModel.test_initializeRunService(
            connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
                await hold?.enterAndWait()
                if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
            },
            expectedPIDPolicyArmer: { _ in true }
        )
        let connectionID = UUID()
        let endpoint = fixture.candidate.domainEndpoint
        fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, windowID, tabID in
            guard windowID == endpoint.windowID, tabID == endpoint.tabID else { return nil }
            return .init(
                runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
            )
        }
        fixture.viewModel.test_linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { token, tabID in
            token.connectionID == connectionID && tabID == endpoint.tabID
        }
        return runService
    }

    /// A compaction that has started but still waits for its routing lease goes no further once its
    /// link is removed.
    func testRemovingLinkWhileAStartedClaudeCompactionWaitsSendsNothing() async throws {
        let previousLimit = await MainActor.run {
            let previous = GlobalSettingsStore.shared.automaticLinkTurnLimit()
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(0, commit: false)
            return previous
        }
        addTeardownBlock {
            await MainActor.run {
                _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            }
        }

        for removesLink in [false, true] {
            let observer = try await makeFixture(windowID: 2)
            observer.session.runState = .running
            let fixture = try await makeFixture(claudeSupportsPhysicalSend: true)
            let session = fixture.session
            let hold = TestReleaseFence(name: "Claude routing lease")
            defer { hold.release() }
            let runService = await installRoutedClaudeRunService(fixture, hold: hold)
            session.providerSessionID = "live-send-stub"
            let linked = try await LiveWindowEndpointHost.link(
                observer: (observer.viewModel, observer.tabID),
                target: (fixture.viewModel, fixture.tabID),
                operation: .monitorCompact
            )
            let outcome = await linked.bridge.compact(target: linked.target, idempotencyKey: "waiting")
            guard case let .receipt(receipt) = outcome else { return XCTFail("Compaction must start: \(outcome)") }
            XCTAssertEqual(receipt.deliveryState, .runStarted)
            let run = try XCTUnwrap(session.agentTask)
            let waiting = await hold.waitUntilEntered()
            XCTAssertTrue(waiting)

            if removesLink { await linked.removeLink() }
            hold.release()

            if removesLink {
                await run.value
                XCTAssertFalse(fixture.events.contains(.providerMessageSent))
                XCTAssertFalse(session.runState.isActive, "The chat is free again")
            } else {
                try await AsyncTestWait.waitUntil("linked compaction reaches the provider") {
                    fixture.events.contains(.providerMessageSent)
                }
                await runService.cancelRun(
                    tabID: fixture.tabID, session: session, completion: .terminalTeardownCompleted
                )
            }
        }
    }

    func testRealCompactPropagatesTurnBudgetRefusalsAndWithholdsUncheckedStartup() async throws {
        let previousLimit = await MainActor.run {
            let previous = GlobalSettingsStore.shared.automaticLinkTurnLimit()
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(0, commit: false)
            return previous
        }
        addTeardownBlock {
            await MainActor.run {
                _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            }
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_installBacking(InMemoryAgentSessionLinkTurnBudgetBacking())
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_resetCachedState()
            }
        }

        let compactRequest = AgentSessionLinkCompactRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Observer"
        )

        // 1. Real `agentSessionLinkPerformCompact` propagates `.turnBudgetExhausted` and `.turnBudgetUnavailable`
        //    directly from `commitAuthorization` (never collapsing them to `.linkRevoked`).
        for expected in [AgentSessionLinkSendCommitOutcome.turnBudgetExhausted, .turnBudgetUnavailable] {
            let fixture = try await makeFixture()
            fixture.session.providerSessionID = "claude-live-session"
            let outcome = await fixture.viewModel.test_linkExecution.agentSessionLinkPerformCompact(
                to: fixture.candidate,
                request: compactRequest,
                liveness: { Self.liveLiveness },
                commitAuthorization: { expected }
            )
            XCTAssertEqual(outcome, .blocked(expected.refusal))
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertFalse(fixture.events.contains(.providerControllerCreated))
        }

        // 2. Enabling turn limit POST-flush inside `sendClaudeNativeMessage` during controller
        //    startup (`startOrResume`, with matching `live-send-stub` session ID so refusal is
        //    strictly the budget guard, not a session-ID mismatch!) withholds `/compact` silently
        //    with zero error rows.
        var controlCheckHit = false
        let asyncCompactFixture = try await makeFixture(
            claudeSupportsPhysicalSend: true,
            claudeOnStartOrResume: {
                await MainActor.run {
                    _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(1, commit: false)
                }
                await AgentSessionActor.run { controlCheckHit = true }
            }
        )
        await installRoutedClaudeRunService(asyncCompactFixture)
        asyncCompactFixture.session.providerSessionID = "live-send-stub"
        let asyncCompactOutcome = await asyncCompactFixture.viewModel.test_linkExecution.agentSessionLinkPerformCompact(
            to: asyncCompactFixture.candidate,
            request: compactRequest,
            liveness: { Self.liveLiveness },
            commitAuthorization: { .committed }
        )
        await asyncCompactFixture.session.agentTask?.value
        XCTAssertTrue(controlCheckHit, "Expected Claude compact to reach final controlCommandRefusal check")
        if case .delivered = asyncCompactOutcome {
            XCTAssertFalse(
                asyncCompactFixture.events.contains(.providerMessageSent),
                "Unchecked Claude compact must abort before controller.sendUserMessage when limit flips during controlCommandRefusal"
            )
            XCTAssertTrue(
                asyncCompactFixture.session.items.filter { $0.kind == .error }.isEmpty,
                "Budget withdrawal must abort silently as .superseded, never via a session-ID mismatch error row"
            )
        } else {
            XCTFail("Expected durable delivery for post-flush compact, got \(asyncCompactOutcome)")
        }

        // 2b. Paid Claude compact completes through controller.sendUserMessage even after outer transaction
        //     releases its composer claim and unregisters `dispatchID`.
        await MainActor.run { _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(1, commit: false) }
        let paidCompactFixture = try await makeFixture(claudeSupportsPhysicalSend: true)
        let paidCompactRunService = await installRoutedClaudeRunService(paidCompactFixture)
        paidCompactFixture.session.providerSessionID = "live-send-stub"
        let paidCompactDispatchID = "compact:paid-claude-\(UUID().uuidString)"
        AgentSessionLinkTurnBudgetWiring.registerPaidDirectTransaction(paidCompactDispatchID)
        var paidCompactRequest = compactRequest
        paidCompactRequest.turnBudgetDispatchID = paidCompactDispatchID
        _ = await paidCompactFixture.viewModel.test_linkExecution.agentSessionLinkPerformCompact(
            to: paidCompactFixture.candidate,
            request: paidCompactRequest,
            liveness: { Self.liveLiveness },
            commitAuthorization: { .committed }
        )
        AgentSessionLinkTurnBudgetWiring.unregisterPaidDirectTransaction(paidCompactDispatchID)
        try await AsyncTestWait.waitUntil("paid Claude compact sends /compact") {
            paidCompactFixture.events.contains(.providerMessageSent)
        }
        await paidCompactRunService.cancelRun(
            tabID: paidCompactFixture.tabID, session: paidCompactFixture.session, completion: .terminalTeardownCompleted
        )

        // 3. Same post-recorder Claude async startup guard for ordinary `send` (unpaid aborts; paid completes
        //    even after outer bridge unregisters `dispatchID` before `agentTask` finishes).
        await MainActor.run { _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(0, commit: false) }
        var sendBoundaryHit = false
        let unpaidSendFixture = try await makeFixture(
            claudeSupportsPhysicalSend: true,
            claudeOnStartOrResume: {
                await MainActor.run {
                    _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(1, commit: false)
                }
            }
        )
        let unpaidSendRunService = await installRoutedClaudeRunService(unpaidSendFixture)
        unpaidSendRunService.testAtClaudeStartupBoundary = { boundary in
            if boundary == .providerInitializationStarted {
                sendBoundaryHit = true
            }
        }
        defer { unpaidSendRunService.testAtClaudeStartupBoundary = nil }
        _ = await send(unpaidSendFixture, request: makeRequest())
        await unpaidSendFixture.session.agentTask?.value
        XCTAssertTrue(sendBoundaryHit)
        XCTAssertFalse(
            unpaidSendFixture.events.contains(.providerMessageSent),
            "Unchecked Claude send must abort before controller.sendUserMessage when limit is enabled during async startup"
        )

        // Paid Claude send: even if outer bridge unregisters `dispatchID` before `agentTask` completes,
        // the immutable guard keeps the paid send authorized through controller.sendUserMessage.
        await MainActor.run { _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(1, commit: false) }
        let paidSendFixture = try await makeFixture(claudeSupportsPhysicalSend: true)
        let paidSendRunService = await installRoutedClaudeRunService(paidSendFixture)
        let paidDispatchID = "send:paid-claude-\(UUID().uuidString)"
        AgentSessionLinkTurnBudgetWiring.registerPaidDirectTransaction(paidDispatchID)
        var paidRequest = makeRequest()
        paidRequest.turnBudgetDispatchID = paidDispatchID
        _ = await send(paidSendFixture, request: paidRequest)
        AgentSessionLinkTurnBudgetWiring.unregisterPaidDirectTransaction(paidDispatchID)
        try await AsyncTestWait.waitUntil("paid Claude send dispatches to provider") {
            paidSendFixture.events.contains(.providerMessageSent)
        }
        await paidSendRunService.cancelRun(
            tabID: paidSendFixture.tabID, session: paidSendFixture.session, completion: .terminalTeardownCompleted
        )
    }

    // MARK: - Named target commands, bidirectional concurrency, and off-main prep

    private actor BidirectionalSendBarrier {
        private let requiredParties: Int
        private var arrived = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(parties: Int) {
            requiredParties = parties
        }

        func arrive() async {
            arrived += 1
            if arrived >= requiredParties {
                let current = waiters
                waiters.removeAll()
                current.forEach { $0.resume() }
                return
            }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
    }

    func testNamedCommandsConcurrentBidirectionalSendsFinishWithOneChargeEach() async throws {
        let fixtureA = try await makeFixture(windowID: 10)
        let fixtureB = try await makeFixture(windowID: 11)
        defer {
            fixtureA.session.saveDebounceTask?.cancel()
            fixtureB.session.saveDebounceTask?.cancel()
        }

        let backing = InMemoryAgentSessionLinkTurnBudgetBacking()
        let budgetWriter = AgentSessionLinkTurnBudgetWriter(backing: backing)
        _ = try await budgetWriter.ensureTable().get()
        let pairAB = try XCTUnwrap(DomainAgentSessionLinkPairKey(fixtureA.sessionID, fixtureB.sessionID))

        let requestAtoB = AgentSessionLinkSendRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: fixtureA.candidate.domainEndpoint,
            observerDisplayName: "Chat A",
            message: "Bidirectional ping A -> B",
            workflow: nil
        )
        let requestBtoA = AgentSessionLinkSendRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: fixtureB.candidate.domainEndpoint,
            observerDisplayName: "Chat B",
            message: "Bidirectional ping B -> A",
            workflow: nil
        )

        let barrier = BidirectionalSendBarrier(parties: 2)
        let cmdAtoB = AgentSessionLinkExecutionRuntime.SendCommand(
            candidate: fixtureB.candidate,
            request: requestAtoB,
            liveness: { Self.liveLiveness }
        )
        let cmdBtoA = AgentSessionLinkExecutionRuntime.SendCommand(
            candidate: fixtureA.candidate,
            request: requestBtoA,
            liveness: { Self.liveLiveness }
        )

        async let outcomeAtoB = fixtureB.viewModel.test_linkExecution.perform(cmdAtoB) {
            await barrier.arrive()
            switch await budgetWriter.spendTurn(pair: pairAB, limit: 2) {
            case .success(.debited): return .committed
            case .success(.exhausted): return .turnBudgetExhausted
            case .failure: return .turnBudgetUnavailable
            }
        }
        async let outcomeBtoA = fixtureA.viewModel.test_linkExecution.perform(cmdBtoA) {
            await barrier.arrive()
            switch await budgetWriter.spendTurn(pair: pairAB, limit: 2) {
            case .success(.debited): return .committed
            case .success(.exhausted): return .turnBudgetExhausted
            case .failure: return .turnBudgetUnavailable
            }
        }

        let (resultAtoB, resultBtoA) = await (outcomeAtoB, outcomeBtoA)
        guard case let .delivered(deliveryB) = resultAtoB else {
            return XCTFail("Expected A -> B send to deliver cleanly without deadlock, got \(resultAtoB)")
        }
        guard case let .delivered(deliveryA) = resultBtoA else {
            return XCTFail("Expected B -> A send to deliver cleanly without deadlock, got \(resultBtoA)")
        }
        XCTAssertTrue(fixtureB.session.items.contains { $0.id == deliveryB.targetItemID })
        XCTAssertTrue(fixtureA.session.items.contains { $0.id == deliveryA.targetItemID })
        XCTAssertFalse(fixtureA.session.isComposerSubmissionInFlight)
        XCTAssertFalse(fixtureB.session.isComposerSubmissionInFlight)

        let usage = try await budgetWriter.readUsage(pairs: [pairAB]).get()
        XCTAssertEqual(usage.count, 1)
        XCTAssertEqual(usage.first?.used, 2, "Both bidirectional sends must charge exactly once each")
        let thirdSpend = try await budgetWriter.spendTurn(pair: pairAB, limit: 2).get()
        guard case .exhausted = thirdSpend else {
            return XCTFail("Pair must be on hold after both bidirectional charges")
        }
    }

    func testNamedTargetCommandsReverifyIdentityAndKeepTargetCleanOnDrift() async throws {
        // 1. SendCommand rejects post-commit target identity drift and releases its composer claim.
        let sendFixture = try await makeFixture(windowID: 20)
        defer { sendFixture.session.saveDebounceTask?.cancel() }
        let sendBeforeCount = sendFixture.session.items.count
        let sendOutcome = await sendFixture.viewModel.test_linkExecution.perform(
            AgentSessionLinkExecutionRuntime.SendCommand(
                candidate: sendFixture.candidate,
                request: makeRequest(message: "Should not land after drift"),
                liveness: { Self.liveLiveness }
            )
        ) {
            sendFixture.session.bindingRestoration.bindingTransitionGeneration += 1
            return .committed
        }
        XCTAssertEqual(sendOutcome, .blocked(.endpointPostSession))
        XCTAssertEqual(sendFixture.session.items.count, sendBeforeCount)
        XCTAssertFalse(sendFixture.session.isComposerSubmissionInFlight)

        // 2. SteerCommand (idle handoff to SendCommand) also refuses target drift cleanly.
        let steerFixture = try await makeFixture(windowID: 21)
        defer { steerFixture.session.saveDebounceTask?.cancel() }
        let steerOutcome = await steerFixture.viewModel.test_linkExecution.perform(
            AgentSessionLinkExecutionRuntime.SteerCommand(
                candidate: steerFixture.candidate,
                request: makeRequest(message: "Steer should refuse after drift"),
                liveness: { Self.liveLiveness }
            )
        ) {
            steerFixture.session.bindingRestoration.bindingTransitionGeneration += 1
            return .committed
        }
        XCTAssertEqual(steerOutcome, .blocked(.endpointPostSession))
        XCTAssertFalse(steerFixture.session.isComposerSubmissionInFlight)

        // 3. StopCommand refuses target drift across commitAuthorization.
        let stopFixture = try await makeFixture(windowID: 22)
        defer { stopFixture.session.saveDebounceTask?.cancel() }
        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(),
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Planning"
        )
        let stopOutcome = await stopFixture.viewModel.test_linkExecution.perform(
            AgentSessionLinkExecutionRuntime.StopCommand(
                candidate: stopFixture.candidate,
                request: stopRequest,
                liveness: { Self.liveLiveness },
                queueHasCommittedDrain: { false },
                withdrawInbound: { true }
            )
        ) {
            stopFixture.session.bindingRestoration.bindingTransitionGeneration += 1
            return .committed
        }
        XCTAssertEqual(stopOutcome, .blocked(.endpointInvalidated))

        // 4. CompactCommand refuses target drift across commitAuthorization and releases its claim.
        let compactFixture = try await makeFixture(windowID: 23)
        defer { compactFixture.session.saveDebounceTask?.cancel() }
        compactFixture.session.providerSessionID = "conv-drift-check"
        let compactRequest = AgentSessionLinkCompactRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Planning"
        )
        let compactOutcome = await compactFixture.viewModel.test_linkExecution.perform(
            AgentSessionLinkExecutionRuntime.CompactCommand(
                candidate: compactFixture.candidate,
                request: compactRequest,
                liveness: { Self.liveLiveness }
            )
        ) {
            compactFixture.session.bindingRestoration.bindingTransitionGeneration += 1
            return .committed
        }
        XCTAssertEqual(compactOutcome, .blocked(.endpointInvalidated))
        XCTAssertFalse(compactFixture.session.isComposerSubmissionInFlight)
    }

    /// Linked Stop and Send commands finish while main is blocked.
    func testOffMainNamedCommandsWhileMainThreadIsBlocked() async throws {
        try XCTSkipUnless(AgentSessionActor.isRunningOffMain, "This launch runs sessions on the main thread")

        let fixture = try await makeFixture(windowID: 24)
        defer { fixture.session.saveDebounceTask?.cancel() }
        let runtime = fixture.viewModel.test_linkExecution
        let candidate = fixture.candidate
        let request = makeRequest(message: "Off-main send command")
        let stopRequest = AgentSessionLinkStopRequest(
            requestID: UUID(),
            linkID: request.linkID,
            linkGeneration: request.linkGeneration,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Planning"
        )

        let outcome = await Task.detached(priority: .userInitiated) {
            let releaseMain = DispatchSemaphore(value: 0)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                    XCTAssertEqual(releaseMain.wait(timeout: .now() + 10), .success, "The work needed the main thread")
                }
            }
            defer { releaseMain.signal() }

            let stopOutcome = await runtime.perform(
                AgentSessionLinkExecutionRuntime.StopCommand(
                    candidate: candidate,
                    request: stopRequest,
                    liveness: { Self.liveLiveness },
                    queueHasCommittedDrain: { false },
                    withdrawInbound: { true }
                ),
                commitAuthorization: { .committed }
            )
            let sendOutcome = await runtime.perform(
                AgentSessionLinkExecutionRuntime.SendCommand(
                    candidate: candidate,
                    request: request,
                    liveness: { Self.liveLiveness }
                ),
                commitAuthorization: { .committed }
            )
            return (stopOutcome, sendOutcome)
        }.value

        if case let .settled(receipt) = outcome.0 {
            XCTAssertEqual(receipt.result, .notRunning)
        } else {
            XCTFail("Expected settled notRunning stop outcome off-main, got \(outcome.0)")
        }
        guard case .delivered = outcome.1 else {
            return XCTFail("Expected off-main SendCommand delivery while main is blocked, got \(outcome.1)")
        }
    }
}

// MARK: - Event log

/// Ordered record of the two side effects whose relative order is the transaction's contract.
final class LiveSendEventLog: @unchecked Sendable {
    enum Event: Equatable {
        case save
        case providerControllerCreated
        case providerSendEntered
        case providerMessageSent
    }

    enum SaverBehavior {
        case succeed
        case fail
        /// Fails the delivery flush and then lets the compensating rollback flush succeed.
        case failFirst
    }

    struct SaveFailure: Error {}

    private let lock = NSLock()
    private var events: [Event] = []
    private var saveCount = 0
    private var savedItemIDs: Set<UUID> = []
    private var savedAttributedItemIDs: Set<UUID> = []

    func record(_ event: Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    /// - Returns: the zero-based index of this save, so a behavior can fail only the first one.
    @discardableResult
    func recordSave(items: [AgentChatItem]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let index = saveCount
        saveCount += 1
        events.append(.save)
        for item in items {
            savedItemIDs.insert(item.id)
            if item.crossSessionAttribution != nil {
                savedAttributedItemIDs.insert(item.id)
            }
        }
        return index
    }

    func count(_ event: Event) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return events.count(where: { $0 == event })
    }

    func contains(_ event: Event) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return events.contains(event)
    }

    func savedItemsContainAttributedRow(id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return savedAttributedItemIDs.contains(id)
    }

    /// True when a save was recorded and no provider was created before it.
    func saveHappenedBeforeProviderStart() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let saveIndex = events.firstIndex(of: .save) else { return false }
        guard let providerIndex = events.firstIndex(of: .providerControllerCreated) else { return true }
        return saveIndex < providerIndex
    }
}

// MARK: - Provider stubs

/// Minimal native runtime stub. The transaction only needs the Claude runner to reach its provider
/// handoff; nothing here should touch a process, a socket, or the filesystem.
private actor LiveSendStubNativeController: NativeAgentRuntimeControlling {
    private var configuration = SessionLinkNativeConfigurationFixture()
    private let stream: AsyncStream<NativeAgentRuntimeEvent>

    private let onSend: @Sendable () -> Void
    private let onSendEntry: @Sendable () -> Void
    private let onStartOrResume: @Sendable () async -> Void
    private let sendFailure: NativeAgentRuntimeControllerError?
    private let supportsPhysicalSend: Bool
    private let continuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation
    private var active = false

    init(
        supportsPhysicalSend: Bool = false, sendFailure: NativeAgentRuntimeControllerError? = nil,
        onSendEntry: @escaping @Sendable () -> Void = {}, onSend: @escaping @Sendable () -> Void = {},
        onStartOrResume: @escaping @Sendable () async -> Void = {}
    ) {
        self.supportsPhysicalSend = supportsPhysicalSend
        self.sendFailure = sendFailure
        self.onSendEntry = onSendEntry
        self.onSend = onSend
        self.onStartOrResume = onStartOrResume
        (stream, continuation) = AsyncStream.makeStream()
        if !supportsPhysicalSend { continuation.finish() }
    }

    var hasActiveSession: Bool {
        active
    }

    var hasTurnInFlight: Bool {
        false
    }

    var events: AsyncStream<NativeAgentRuntimeEvent> {
        stream
    }

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}

    func startOrResume(
        existingSessionID _: String?,
        model _: String?,
        effortLevel _: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride _: String?
    ) async throws -> NativeAgentRuntimeSessionRef {
        await onStartOrResume()
        configuration.replaceProcess()
        active = supportsPhysicalSend
        return NativeAgentRuntimeSessionRef(sessionID: "live-send-stub")
    }

    func currentSessionRef() -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: "live-send-stub")
    }

    func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
        _ = configuration.apply()
    }

    func applyModelAndEffortWithProof(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> NativeAgentRuntimeConfigurationApplication {
        configuration.apply()
    }

    func sendUserMessage(_: String, configuration proof: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
        onSendEntry()
        try configuration.validate(proof)
        if case .configurationNotCurrent? = sendFailure { throw NativeAgentRuntimeControllerError.configurationNotCurrent }
        onSend()
        if let sendFailure { throw sendFailure }
        return UUID()
    }

    func sendUserMessage(_: String) async throws -> UUID {
        onSend()
        return UUID()
    }

    func interruptTurn(reason _: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }

    func shutdown() {
        active = false
        continuation.finish()
        configuration.replaceProcess()
    }

    func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) {}
}
