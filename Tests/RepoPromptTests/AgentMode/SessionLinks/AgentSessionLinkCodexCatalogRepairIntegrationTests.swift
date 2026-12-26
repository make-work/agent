import Combine
import Darwin
import Foundation
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import XCTest

/// Covers the production server path that repairs a stale Codex catalog when an exact grant is
/// restored, including an inbound-only created lane.
@MainActor
final class AgentSessionLinkCodexCatalogRepairIntegrationTests: XCTestCase {
    private let clientName = AgentProviderKind.openCodeMCPClientID

    func testRestoredOutboundGrantInvalidationRepairsCodexCatalogThroughServerProjection() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: true)
    }

    func testRestoredCreatedLaneInboundGrantRepairsCodexCatalogWithoutOutboundAuthority() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false)
    }

    func testActivatedNoLinkRepairsCatalogOnNextTurn() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false, surfaceTransition: .activation)
    }

    func testReducedCatalogUpgradeRepairsOnceAfterQuiescence() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: true, surfaceTransition: .upgrade)
    }

    func testBareOrchestratorCanDiscoverScopeRequestsWithoutAnyGrant() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false, surfaceTransition: .orchestrator)
    }

    func testDelegationEligibilityAndForcedRelistPreserveRoleSizedOversightSurface() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false, surfaceTransition: .delegation)
    }

    func testToolbarActivationAndRetirementRelistScopeEligibilityWithoutGrantingAuthority() async throws {
        try await assertRestoredGrantRepairsCatalog(outbound: false, surfaceTransition: .toolbar)
    }

    func testIgnoredScopeGrantNotificationRepairsCatalogAfterQuiescence() async throws {
        // With oversight enabled, an eligible session lists session_admin from its first turn, so a
        // scope grant or revocation does not change its surface and needs no repair. The repair
        // path remains for the oversight-disabled surface, where only scope authority lists it.
        for oversightEnabled in [false] {
            try await assertRestoredGrantRepairsCatalog(
                outbound: false, surfaceTransition: .delegationGrant, oversightEnabled: oversightEnabled
            )
        }
    }

    func testIgnoredScopeRevocationNotificationRepairsCatalogAfterQuiescence() async throws {
        // With oversight enabled, an eligible session lists session_admin from its first turn, so a
        // scope grant or revocation does not change its surface and needs no repair. The repair
        // path remains for the oversight-disabled surface, where only scope authority lists it.
        for oversightEnabled in [false] {
            try await assertRestoredGrantRepairsCatalog(
                outbound: false, surfaceTransition: .delegationRevocation, oversightEnabled: oversightEnabled
            )
        }
    }

    private enum SurfaceTransition { case activation, upgrade, orchestrator, delegation, toolbar, delegationGrant, delegationRevocation }

    private func assertRestoredGrantRepairsCatalog(
        outbound: Bool, surfaceTransition: SurfaceTransition? = nil, oversightEnabled: Bool = true
    ) async throws {
        #if DEBUG
            let manager = ServerNetworkManager(
                domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost
            )
            let window = makeWindow()
            WindowStatesManager.shared.registerWindowState(window)
            let runID = UUID()
            let connectionID = UUID()
            let tabID = UUID()
            let conversationID = "restored-oversight-thread"
            let rolloutPath = "/tmp/restored-oversight-rollout.jsonl"

            let catalogHandle: MCPDomainToolRegistrationHandle
            do {
                try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
                catalogHandle = try await window.mcpServer.routeResources.registerCatalog(
                    window.mcpServer.windowMCPToolCatalogService
                )
            } catch {
                WindowStatesManager.shared.unregisterWindowState(window)
                throw error
            }
            addTeardownBlock { @MainActor in
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(
                    anyActive: nil,
                    outbound: nil
                )
                await self.cleanup(
                    manager: manager,
                    runID: runID,
                    connectionID: connectionID,
                    windowID: window.windowID
                )
                await window.mcpServer.routeResources.unregisterCatalog(catalogHandle)
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
            }

            await window.workspaceManager.awaitInitialized()
            try await installRoutingSnapshot(for: tabID, in: window)
            await window.agentModeViewModel.test_ensureRuntimeBootstrapped()
            let session = await window.agentModeViewModel.session(for: tabID)
            let controller = LifecycleNoopCodexController(recorder: LifecycleRecorder())
            await AgentSessionActor.run {
                session.selectedAgent = .codexExec
                session.hasLoadedPersistedState = true
                session.createdByOverseerSessionID = outbound || surfaceTransition != nil ? nil : UUID()
                session.installRunID(runID)
                session.codexConversationID = conversationID
                session.codexRolloutPath = rolloutPath
                session.codexController = controller
            }
            // Catalog repair begins with an existing restored conversation.
            let installedBinding = await window.agentModeViewModel.test_installPersistentSessionBinding(
                sessionID: UUID(), on: session, updateWorkspaceMetadata: true
            )
            _ = try XCTUnwrap(installedBinding)
            let (isAuthoritative, scopeSessionID) = try await AgentSessionActor.run {
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
                return (
                    session.qualifiedRestorationReadiness.isAuthoritative,
                    try XCTUnwrap(session.activeAgentSessionID)
                )
            }
            XCTAssertTrue(isAuthoritative)
            let endpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(
                window.agentModeViewModel,
                tabID: tabID
            )
            let windowID = window.windowID
            let agentModeViewModel = window.agentModeViewModel
            let isScopeRepair = surfaceTransition == .delegationGrant || surfaceTransition == .delegationRevocation
            func grantScope() async throws -> UUID {
                let scopeID = try await AgentSessionActor.run {
                    let scopes = AgentSessionLinkRuntimeBridge.shared.delegationScopes
                    let request = try scopes.requestScope(
                        requesterSessionID: scopeSessionID, requesterTabID: tabID,
                        kind: .tree(rootSessionID: scopeSessionID), capabilities: [.observe],
                        guardrails: .init(), reason: nil, idempotencyKey: nil
                    ).get()
                    let scope = try scopes.approve(
                        requestID: request.id, presentedWindowID: windowID,
                        presentedTabID: tabID, presentedSessionID: scopeSessionID
                    ).get()
                    return scope.id
                }
                addTeardownBlock {
                    await AgentSessionActor.run {
                        _ = AgentSessionLinkRuntimeBridge.shared.delegationScopes.revoke(scopeID: scopeID)
                    }
                }
                return scopeID
            }
            var scopeToRevoke: UUID?
            if isScopeRepair {
                let availability = ToolAvailabilityStore.shared
                let wasEnabled = availability.isEnabled(MCPWindowToolName.agentSessionLink)
                XCTAssertTrue(availability.isEnabled(MCPWindowToolName.sessionAdmin))
                await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: oversightEnabled)
                addTeardownBlock { @MainActor in
                    await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: wasEnabled)
                }
                if surfaceTransition == .delegationRevocation { scopeToRevoke = try await grantScope() }
            }
            await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: surfaceTransition == .upgrade ? [endpoint] : [], outbound: [])
            if surfaceTransition != nil {
                await AgentSessionActor.run { session.runState = .running }
            }
            await installAuthoritativePolicy(
                manager: manager,
                runID: runID,
                tabID: tabID,
                windowID: window.windowID,
                allowsAgentExternalControlTools: surfaceTransition == .orchestrator
            )
            await manager.registerExpectedAgentPID(getpid(), for: clientName, runID: runID)
            let testConnection = TestMCPServerConnection()
            await manager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: connectionID,
                connection: testConnection,
                pendingClientID: clientName
            )
            let applied = await manager.debugApplyPendingPolicy(
                clientName: clientName,
                connectionID: connectionID,
                clientPid: Int(getpid()),
                bootstrapClientName: "repoprompt_ce_cli_debug",
                sessionKey: "catalog-repair-\(runID.uuidString)",
                pidGateTimeout: 0.25,
                requireRunRouting: true
            )
            XCTAssertEqual(applied.outcome, "applied")

            let names = try await manager.debugListToolNames(for: connectionID)
            XCTAssertEqual(names.contains(MCPWindowToolName.agentSessionLink), surfaceTransition == .upgrade)
            let unlinkedProjection = await manager.debugRunCatalogProjection(for: runID)
            let unlinked = try XCTUnwrap(unlinkedProjection)
            XCTAssertEqual(unlinked.hasAgentSessionLink, surfaceTransition == .upgrade)
            XCTAssertEqual(unlinked.hasActiveOutboundLink, false)
            let (initialObservedGeneration, hasInitialController, sessionID) = try await AgentSessionActor.run {
                (
                    session.codexSessionLinkCatalogRepairCycle?.observedControllerGeneration,
                    session.codexController != nil,
                    try XCTUnwrap(session.activeAgentSessionID)
                )
            }
            XCTAssertNil(initialObservedGeneration)
            XCTAssertTrue(hasInitialController)

            if surfaceTransition == .orchestrator {
                XCTAssertTrue(names.contains(MCPWindowToolName.sessionAdmin), "Bare orchestrators can request authority, not exercise it")
                let hasLiveScope = await AgentSessionActor.run {
                    AgentSessionLinkRuntimeBridge.shared.delegationScopes.hasLiveScope(grantedTo: sessionID)
                }
                XCTAssertFalse(hasLiveScope)
                return
            }
            if surfaceTransition == .toolbar {
                XCTAssertTrue(names.contains(MCPWindowToolName.sessionAdmin), "An eligible session can request a scope from its first turn")
                WindowStatesManager.shared.syncAgentSessionLinksHostTopologySnapshot()
                let host = WindowStatesManager.shared.agentSessionLinksHost
                let (authority, bridge) = await AgentSessionActor.run {
                    let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                        runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
                    ))
                    let bridge = AgentSessionLinkRuntimeBridge(
                        authority: authority, host: host,
                        toolAdvertisementInvalidator: { await manager.notifyToolListChangedForAgentSession($0) }
                    )
                    bridge.attach(host: host)
                    return (authority, bridge)
                }
                defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
                let availability = ToolAvailabilityStore.shared
                let oversightWasEnabled = availability.isEnabled(MCPWindowToolName.agentSessionLink)
                XCTAssertTrue(oversightWasEnabled)
                addTeardownBlock { @MainActor in
                    await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: oversightWasEnabled)
                }
                for (keepScope, disableOversight) in [(false, false), (false, true), (true, true)] {
                    let beforeActivation = await testConnection.notificationCount()
                    let expected = try await AgentSessionActor.run {
                        try XCTUnwrap(agentModeViewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint))
                    }
                    let enabled = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
                    XCTAssertTrue(enabled)
                    let afterActivation = await testConnection.notificationCount()
                    XCTAssertGreaterThan(afterActivation, beforeActivation, "Toolbar consent relists the exact running Agent route")
                    let activatedNames = try await manager.debugListToolNames(for: connectionID)
                    XCTAssertTrue(activatedNames.contains(MCPWindowToolName.sessionAdmin))
                    XCTAssertTrue(activatedNames.contains(MCPWindowToolName.agentSessionLink))
                    // Activation exposes controls but retains targeted bootstrap discovery.
                    XCTAssertTrue(activatedNames.contains(MCPWindowToolName.becomeOverseer))
                    let hasLiveScopeAfterOptIn = await AgentSessionActor.run {
                        AgentSessionLinkRuntimeBridge.shared.delegationScopes.hasLiveScope(grantedTo: sessionID)
                    }
                    XCTAssertFalse(hasLiveScopeAfterOptIn, "Opt-in is discovery, not user-granted scope authority")
                    let links = await authority.links(forObserver: sessionID)
                    XCTAssertTrue(links.items.isEmpty, "Toolbar consent never manufactures a link")
                    var scopeID: UUID?
                    if keepScope {
                        scopeID = try await grantScope()
                    }
                    if disableOversight {
                        await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: false)
                        let disabledNames = try await manager.debugListToolNames(for: connectionID)
                        XCTAssertEqual(disabledNames.contains(MCPWindowToolName.sessionAdmin), keepScope, "Disabled oversight withdraws opt-in-only scope requests, not independently approved scope authority")
                        XCTAssertFalse(disabledNames.contains(MCPWindowToolName.agentSessionLink))
                        XCTAssertFalse(disabledNames.contains(MCPWindowToolName.becomeOverseer))
                        let hasActivation = await AgentSessionActor.run { session.oversight.overseerActivation != nil }
                        XCTAssertTrue(hasActivation, "Availability changes do not retire user consent")
                    }
                    let beforeRetirement = await testConnection.notificationCount()
                    await AgentSessionActor.run { session.oversight.overseerActivation = nil }
                    if !disableOversight {
                        try await AsyncTestWait.waitUntil("activation retirement relists the exact Agent route") {
                            await testConnection.notificationCount() > beforeRetirement
                        }
                    }
                    let retiredNames = try await manager.debugListToolNames(for: connectionID)
                    XCTAssertEqual(
                        retiredNames.contains(MCPWindowToolName.sessionAdmin), keepScope || !disableOversight,
                        "Retirement keeps scope requests for an eligible session; disabled oversight keeps only approved scope authority"
                    )
                    XCTAssertFalse(retiredNames.contains(MCPWindowToolName.agentSessionLink), "A durable scope does not fabricate oversight activation or pair grants")
                    XCTAssertEqual(retiredNames.contains(MCPWindowToolName.becomeOverseer), !disableOversight)
                    if let scopeID {
                        await AgentSessionActor.run {
                            _ = AgentSessionLinkRuntimeBridge.shared.delegationScopes.revoke(scopeID: scopeID)
                        }
                        let beforeRevoke = await testConnection.notificationCount()
                        await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: true)
                        let afterRevoke = await testConnection.notificationCount()
                        XCTAssertGreaterThan(afterRevoke, beforeRevoke, "Scope-only withdrawal relists despite an unchanged oversight fingerprint")
                        let revokedNames = try await manager.debugListToolNames(for: connectionID)
                        XCTAssertFalse(revokedNames.contains(MCPWindowToolName.sessionAdmin))
                    }
                    if disableOversight {
                        await availability.toggle(MCPWindowToolName.agentSessionLink, enabled: true)
                        await manager.notifyToolListChangedForAgentSession(sessionID)
                        let reenabledNames = try await manager.debugListToolNames(for: connectionID)
                        XCTAssertTrue(reenabledNames.contains(MCPWindowToolName.sessionAdmin), "Re-enabling the family restores scope requests for an eligible session")
                        XCTAssertFalse(reenabledNames.contains(MCPWindowToolName.agentSessionLink), "Re-enabling the family cannot revive retired opt-in")
                        XCTAssertTrue(reenabledNames.contains(MCPWindowToolName.becomeOverseer))
                    }
                }
                let toolbarEndState = await AgentSessionActor.run {
                    (
                        runID: session.runID,
                        sameController: session.codexController === controller,
                        hasPendingAutoWake: session.oversight.pendingAutoWake != nil
                    )
                }
                XCTAssertEqual(toolbarEndState.runID, runID)
                XCTAssertTrue(toolbarEndState.sameController, "Discovery cannot replace a held provider")
                XCTAssertFalse(toolbarEndState.hasPendingAutoWake, "Opt-in and retirement never manufacture a turn")
                return
            }
            if surfaceTransition == .delegation {
                // An eligible session lists session_admin to request a scope; listing grants nothing.
                XCTAssertTrue(names.contains(MCPWindowToolName.sessionAdmin))
                // Inbound oversight alone is not a scope request/administration grant.
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: [endpoint], outbound: [])
                let inboundNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(inboundNames.contains(MCPWindowToolName.agentSessionLink))
                XCTAssertTrue(inboundNames.contains(MCPWindowToolName.sessionAdmin))
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: [endpoint], outbound: [endpoint])
                let outboundNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(outboundNames.contains(MCPWindowToolName.sessionAdmin))
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: [], outbound: [])
                let noLinkNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(noLinkNames.contains(MCPWindowToolName.sessionAdmin))

                let grantedScopeID = try await grantScope()
                let notificationsBeforeGrant = await testConnection.notificationCount()
                await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: true)
                let notificationsAfterGrant = await testConnection.notificationCount()
                XCTAssertGreaterThan(notificationsAfterGrant, notificationsBeforeGrant, "A scope-only grant must relist even when every link fact is unchanged")
                let scopedNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(scopedNames.contains(MCPWindowToolName.sessionAdmin))
                XCTAssertFalse(scopedNames.contains(MCPWindowToolName.agentSessionLink), "A scope does not fabricate pair or activated-overseer authority")
                await AgentSessionActor.run {
                    _ = AgentSessionLinkRuntimeBridge.shared.delegationScopes.revoke(scopeID: grantedScopeID)
                }
                await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: true)
                let revokedNames = try await manager.debugListToolNames(for: connectionID)
                XCTAssertTrue(revokedNames.contains(MCPWindowToolName.sessionAdmin))
                let delegationEndState = await AgentSessionActor.run {
                    (
                        hasLiveScope: AgentSessionLinkRuntimeBridge.shared.delegationScopes.hasLiveScope(grantedTo: sessionID),
                        runID: session.runID,
                        hasCodexController: session.codexController != nil
                    )
                }
                XCTAssertFalse(delegationEndState.hasLiveScope, "Listing survives revocation; authority does not")
                XCTAssertEqual(delegationEndState.runID, runID, "Scope discovery never retargets the run")
                XCTAssertTrue(delegationEndState.hasCodexController, "Scope changes do not recycle a running provider")
                return
            }
            let sourceGeneration = await AgentSessionActor.run { session.codexControllerGeneration }
            if isScopeRepair {
                XCTAssertEqual(names.contains(MCPWindowToolName.sessionAdmin), surfaceTransition == .delegationRevocation)
                if let scopeToRevoke {
                    await AgentSessionActor.run {
                        _ = AgentSessionLinkRuntimeBridge.shared.delegationScopes.revoke(scopeID: scopeToRevoke)
                    }
                } else {
                    _ = try await grantScope()
                }
            } else if surfaceTransition == .activation {
                let state = try await AgentSessionActor.run {
                    try XCTUnwrap(agentModeViewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint))
                }
                let activated = await window.agentModeViewModel.agentSessionLinkActivateOverseer(for: endpoint, expected: state)
                XCTAssertTrue(activated)
            } else {
                await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: [endpoint], outbound: outbound ? [endpoint] : [])
            }
            // This connection records notifications but intentionally does not relist: exercise
            // the stale client catalog rather than healing it in the test before reconciliation.
            await manager.notifyToolListChangedForAgentSession(sessionID, forceRelist: isScopeRepair)

            let stuckProjection = await manager.debugRunCatalogProjection(for: runID)
            let stuck = try XCTUnwrap(stuckProjection)
            XCTAssertEqual(stuck.hasAgentSessionLink, surfaceTransition == .upgrade)
            if surfaceTransition != nil {
                XCTAssertNotEqual(stuck.expectedSurface, stuck.returnedSurface)
                XCTAssertEqual(stuck.returnedSurface, unlinked.returnedSurface)
                let busyState = await AgentSessionActor.run {
                    (
                        hasController: session.codexController != nil,
                        runID: session.runID,
                        observedGeneration: session.codexSessionLinkCatalogRepairCycle?.observedControllerGeneration
                    )
                }
                XCTAssertTrue(busyState.hasController, "Busy provider is not replaced")
                XCTAssertEqual(busyState.runID, runID)
                XCTAssertEqual(busyState.observedGeneration, sourceGeneration)
                if isScopeRepair {
                    XCTAssertFalse(stuck.hasAnyActiveLink == true)
                    XCTAssertTrue(AgentSessionLinkCatalogSurface.differs(
                        toolName: MCPWindowToolName.sessionAdmin,
                        expected: stuck.expectedSurface, returned: stuck.returnedSurface
                    ))
                }
                await AgentSessionActor.run {
                    session.runState = .completed
                    agentModeViewModel.test_runtimeHost.codexCoordinator.codexRepairSessionLinkCatalogIfQuiescent(for: session)
                }
            }
            XCTAssertEqual(stuck.hasActiveOutboundLink, outbound)
            XCTAssertEqual(stuck.routeToken?.observerEndpoint, endpoint)
            XCTAssertEqual(stuck.isReady, surfaceTransition == .upgrade, "Schema freshness is not outbound prompt authority")
            let retiredState = await AgentSessionActor.run {
                (
                    runID: session.runID,
                    hasController: session.codexController != nil,
                    conversationID: session.codexConversationID,
                    rolloutPath: session.codexRolloutPath,
                    observedGeneration: session.codexSessionLinkCatalogRepairCycle?.observedControllerGeneration,
                    generation: session.codexControllerGeneration,
                    hasPendingAutoWake: session.oversight.pendingAutoWake != nil,
                    hasActivation: session.oversight.overseerActivation != nil
                )
            }
            XCTAssertNil(retiredState.runID, "the stale process run is retired so cold bootstrap applies")
            XCTAssertFalse(retiredState.hasController, "exactly one controller replacement")
            XCTAssertEqual(retiredState.conversationID, conversationID)
            XCTAssertEqual(retiredState.rolloutPath, rolloutPath)
            XCTAssertEqual(retiredState.observedGeneration, sourceGeneration)
            XCTAssertNotEqual(sourceGeneration, retiredState.generation)
            if surfaceTransition != nil {
                XCTAssertFalse(retiredState.hasPendingAutoWake, "An empty passive queue never manufactures a continuation")
                XCTAssertEqual(retiredState.hasActivation, surfaceTransition == .activation)
                let spentGeneration = retiredState.generation
                let generationAfterRepeatRepair = await AgentSessionActor.run {
                    agentModeViewModel.test_runtimeHost.codexCoordinator.codexRepairSessionLinkCatalogIfQuiescent(for: session)
                    return session.codexControllerGeneration
                }
                XCTAssertEqual(generationAfterRepeatRepair, spentGeneration)
                // Production retirement clears the old run's provider PID when its transport
                // terminates (CodexAppServerClient.finishTransportTermination). This no-op controller
                // has no process, and both runs share the XCTest PID, so mirror that clear; otherwise
                // the retired run still looks like a live ancestor and the next bootstrap is
                // correctly refused as ambiguous_run_policy.
                await manager.clearExpectedAgentPID(getpid(), for: clientName, runID: runID)
                // The next ordinary installed run re-lists the full surface; no synthetic turn.
                let nextRunID = UUID()
                let nextConnectionID = UUID()
                await AgentSessionActor.run {
                    session.installRunID(nextRunID)
                    session.codexController = LifecycleNoopCodexController(recorder: LifecycleRecorder())
                }
                await installAuthoritativePolicy(manager: manager, runID: nextRunID, tabID: tabID, windowID: window.windowID)
                await manager.registerExpectedAgentPID(getpid(), for: clientName, runID: nextRunID)
                await manager.debugInstallDirectAdmissionConnectionForTesting(connectionID: nextConnectionID, connection: TestMCPServerConnection(), pendingClientID: clientName)
                let nextApplied = await manager.debugApplyPendingPolicy(clientName: clientName, connectionID: nextConnectionID, clientPid: Int(getpid()), bootstrapClientName: "repoprompt_ce_cli_debug", sessionKey: "next-\(nextRunID)", pidGateTimeout: 0.25, requireRunRouting: true)
                XCTAssertEqual(nextApplied.outcome, "applied")
                let nextNames = try await manager.debugListToolNames(for: nextConnectionID)
                XCTAssertEqual(nextNames.contains(MCPWindowToolName.agentSessionLink), !isScopeRepair)
                XCTAssertEqual(nextNames.contains(MCPWindowToolName.becomeOverseer), oversightEnabled, "Eligible roles retain targeted bootstrap; disabled oversight still removes it")
                if isScopeRepair {
                    XCTAssertEqual(nextNames.contains(MCPWindowToolName.sessionAdmin), surfaceTransition == .delegationGrant)
                } else if surfaceTransition == .activation {
                    XCTAssertTrue(nextNames.contains(MCPWindowToolName.sessionAdmin), "A still-activated zero-link overseer can request a scope on the next ordinary run")
                }
                let healed = await manager.debugRunCatalogProjection(for: nextRunID)
                XCTAssertEqual(healed?.expectedSurface, healed?.returnedSurface)
                XCTAssertEqual(healed?.returnedSurface, stuck.expectedSurface)
                let healedSessionState = await AgentSessionActor.run {
                    (
                        hasRepairCycle: session.codexSessionLinkCatalogRepairCycle != nil,
                        conversationID: session.codexConversationID,
                        rolloutPath: session.codexRolloutPath
                    )
                }
                XCTAssertFalse(healedSessionState.hasRepairCycle)
                XCTAssertEqual(healedSessionState.conversationID, conversationID)
                XCTAssertEqual(healedSessionState.rolloutPath, rolloutPath)
                await cleanup(manager: manager, runID: nextRunID, connectionID: nextConnectionID, windowID: window.windowID)
            }
        #else
            throw XCTSkip("Run catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    #if DEBUG
        private func installRoutingSnapshot(for tabID: UUID, in window: WindowState) async throws {
            let workspace = window.workspaceManager.createWorkspace(
                name: "Run catalog observation \(UUID().uuidString.prefix(8))",
                repoPaths: [],
                ephemeral: true
            )
            let switchResult = await window.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "runCatalogObservationInitial"
            )
            XCTAssertEqual(switchResult, .switched)
            let workspaceIndex = try XCTUnwrap(
                window.workspaceManager.workspaces.firstIndex { $0.id == workspace.id }
            )
            window.workspaceManager.workspaces[workspaceIndex].composeTabs = [
                ComposeTabState(id: tabID, name: "Run catalog observation")
            ]
            window.workspaceManager.workspaces[workspaceIndex].activeComposeTabID = tabID
            let reloadResult = await window.workspaceManager.reactivateWorkspaceAfterReplacement(
                window.workspaceManager.workspaces[workspaceIndex],
                reason: "runCatalogObservationTab"
            )
            XCTAssertEqual(reloadResult, .switched)
            let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            window.promptManager.loadComposeTabsFromWorkspace(activeWorkspace, syncPromptText: true)
        }

        private func makeWindow() -> WindowState {
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            return window
        }

        private func installAuthoritativePolicy(
            manager: ServerNetworkManager,
            runID: UUID,
            tabID: UUID,
            windowID: Int,
            allowsAgentExternalControlTools: Bool = false
        ) async {
            await manager.installClientConnectionPolicy(
                for: clientName,
                windowID: windowID,
                restrictedTools: AgentModeMCPToolPolicy.restrictedTools,
                oneShot: true,
                reason: "Restored oversight catalog repair integration test",
                ttl: 10,
                tabID: tabID,
                runID: runID,
                additionalTools: nil,
                purpose: .agentModeRun,
                taskLabelKind: nil,
                allowsAgentExternalControlTools: allowsAgentExternalControlTools,
                requiresExpectedAgentPID: true
            )
        }

        private func cleanup(
            manager: ServerNetworkManager,
            runID: UUID,
            connectionID: UUID,
            windowID: Int
        ) async {
            await manager.clearExpectedAgentPID(getpid(), for: clientName, runID: runID)
            await manager.clearClientConnectionPolicy(for: clientName, windowID: windowID, runID: runID)
            await manager.removeConnection(connectionID)
            await manager.cleanupRunRoutingState(for: runID, windowID: windowID)
        }

    #endif
}

#if DEBUG
    /// Pins RP's live absent-to-present discovery, not any vendor's model-side tool cache.
    @MainActor
    final class AgentSessionLinkLiveDiscoveryTests: XCTestCase {
        func testUserOverseeGrantRefreshesExactAgentRouteDuringHeldProviderTurn() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery()
            }
        }

        func testActivatedTwoLaneContractInSelectedWorkspaceUsesProductionAdmissionAndReturnedCalls() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true, contractJourney: true)
            }
        }

        func testBecomeOverseerRefreshesExactAgentRouteWithoutGrantDuringHeldTurn() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true)
            }
        }

        func testFamilyDisableAndReenableBeforeProofSubscriptionRejectsOriginalInvocation() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true, originalQualificationFamilyABA: true)
            }
        }

        func testUnrelatedConnectionAndRunPolicyChurnPreservesPendingBootstrap() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true, proofMutation: .unrelatedRoute)
            }
        }

        func testExactConnectionPolicyABADuringQualificationRejectsPendingBootstrap() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(activate: true, proofMutation: .exactConnectionPolicyABA)
            }
        }

        func testW3RingClaudeFirstDoesNotEchoQuietClosures() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(w0fProvider: .claudeCode, w3Ring: true)
            }
        }

        func testW3RingCodexFirstDoesNotEchoQuietClosures() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(w0fProvider: .codexExec, w3Ring: true)
            }
        }

        func testW3LateW1MarkerDuringW2KeepsItsOwnCertificateAndLeavesW2Ordinary() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(w0fProvider: .claudeCode, w2Probe: .lateMarker)
            }
        }

        func testW3InactiveDispatchRequiresCurrentOrdinaryBaseline() async throws {
            for stale in [false, true] {
                try await MCPSharedServerTestLease.shared.withLease { _ in
                    try await self.exerciseLiveDiscovery(w0fProvider: .claudeCode, w2Probe: .inactiveBaseline(stale: stale))
                }
            }
        }

        func testW3TerminalCertificateRejectsChangedMemberRowAtomically() async throws {
            for kind in [AgentProviderKind.claudeCode, .codexExec] {
                try await MCPSharedServerTestLease.shared.withLease { _ in
                    try await self.exerciseLiveDiscovery(w0fProvider: kind, w2Probe: .terminal(corrupt: true))
                }
            }
        }

        func testW4ProvisionalReplyNeverAppearsInAnyPublishedSnapshot() async throws {
            for delayed in [false, true] {
                try await MCPSharedServerTestLease.shared.withLease { _ in
                    try await self.exerciseLiveDiscovery(w0fProvider: .claudeCode, w2Probe: .terminal(delayed: delayed), w4Display: true)
                }
            }
        }

        func testW4RepeatWakePreservesEveryPublishedBlockAndSummary() async throws {
            for tools in [0, 8, 9] {
                try await MCPSharedServerTestLease.shared.withLease { _ in
                    try await self.exerciseLiveDiscovery(w0fProvider: .claudeCode, w2Probe: .repeatDisplay(tools: tools))
                }
            }
        }

        func testW4OrdinaryPromotionReleasesStagedRowsWithoutHidingSiblings() async throws {
            let probes: [W2Probe] = [.terminal(tool: "unknown_quiet_probe", delayed: true), .terminal(reply: "Finished the work.", delayed: true), .terminal(delayed: true, cancel: true)]
            for probe in probes {
                try await MCPSharedServerTestLease.shared.withLease { _ in
                    try await self.exerciseLiveDiscovery(w0fProvider: .claudeCode, w2Probe: probe, w4Display: true)
                }
            }
        }

        func testW2TokenReplyIsQuietAtTheRealTerminalAfterTheToolQueueDrains() async throws {
            for kind in [AgentProviderKind.claudeCode, .codexExec] {
                for delayed in [false, true] {
                    try await MCPSharedServerTestLease.shared.withLease { _ in
                        try await self.exerciseLiveDiscovery(w0fProvider: kind, w2Probe: .terminal(delayed: delayed))
                    }
                }
            }
        }

        /// A request that was answered, one that was refused, and one still queued when the turn ends
        /// all count, whatever the reply says.
        func testW2AnyHostToolRequestOrOtherReplyStaysOrdinaryAtTheRealTerminal() async throws {
            let probes: [W2Probe] = [
                .terminal(tool: MCPWindowToolName.agentSessionLink), .terminal(tool: "unknown_quiet_probe"),
                .terminal(tool: "self_noop"), .terminal(tool: "unknown_quiet_probe", delayed: true),
                .terminal(reply: nil), .terminal(reply: "[rp:noop] All clear."), .terminal(tracked: false)
            ]
            for kind in [AgentProviderKind.claudeCode, .codexExec] {
                for probe in probes {
                    try await MCPSharedServerTestLease.shared.withLease { _ in
                        try await self.exerciseLiveDiscovery(w0fProvider: kind, w2Probe: probe)
                    }
                }
            }
        }

        func testW2RunServiceStopDuringQueuedObservationCutSettlesExactlyOnce() async throws {
            for kind in [AgentProviderKind.claudeCode, .codexExec] {
                try await MCPSharedServerTestLease.shared.withLease { _ in
                    try await self.exerciseLiveDiscovery(w0fProvider: kind, w2Probe: .terminal(delayed: true, cancel: true))
                }
            }
        }

        func testW2AttentionArrivingAfterRoutineMarkDemotesTheReleasedAttempt() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(w0fProvider: .codexExec, w2Probe: .lateAttention)
            }
        }

        func testKeepAliveInvitesQuietCloseOnlyWithoutOrdinaryWork() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(w0fProvider: .claudeCode, w2Probe: .periodicQuiet)
            }
        }

        private enum W2Probe {
            case periodicQuiet
            case repeatDisplay(tools: Int)
            case lateMarker
            case inactiveBaseline(stale: Bool)
            case terminal(
                reply: String? = AgentQuietCheckInMode.token, tool: String? = nil, delayed: Bool = false,
                tracked: Bool = true, cancel: Bool = false, corrupt: Bool = false
            )
            case lateAttention

            var usesPhysicalWake: Bool {
                switch self {
                case .lateMarker, .inactiveBaseline: true
                default: false
                }
            }
        }

        private enum ProofMutation {
            case unrelatedRoute
            case exactConnectionPolicyABA
        }

        func testInboundCreationPromotesReducedCatalogToFullDuringHeldTurn() async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await self.exerciseLiveDiscovery(inbound: true)
            }
        }

        /// Serialized app ingress and native event consumption with controlled providers.
        /// Socket approval/full-access inputs are explicit test grants, never inferred from a reply.
        private func exerciseTwoLaneContractInRoutedWorkspace(
            connection: PersistentMCPTestEndpoint, window: WindowState, observerID: UUID, workspaceID: UUID,
            laneCreated: @MainActor (UUID) -> Void,
            controllers: @escaping @MainActor () -> [UUID: MonitorFakeNativeController]
        ) async throws {
            let settings = GlobalSettingsStore.shared
            let originalProfile = settings.globalAgentModelsProfile()
            defer {
                settings.setGlobalAgentModelsProfile(originalProfile, contextBuilderWriteIntent: .preserveExistingOwnership)
                AgentModelCatalogRuntime.shared.invalidate(.claudeCode)
            }
            var profile = originalProfile
            profile.mcpAgentRoleOverrides = ["explore": "claudeCode:sonnet:high"]
            profile.mcpAgentRoleModelParameters = [:]
            settings.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)
            window.apiSettingsViewModel.isClaudeCodeConnected = true
            try await AsyncTestWait.waitUntil("contract model availability") { window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable }
            AgentModelCatalogRuntime.shared.record([
                AgentModelOption(rawValue: "sonnet:high", displayName: "Contract model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
            ], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))

            @MainActor func call(_ tool: String, _ arguments: [String: Any]) async throws -> [String: Any] {
                // _rawJSON controls response presentation, not service arguments.
                var wire = arguments
                wire["_rawJSON"] = true
                let response = try await connection.callTool(name: tool, arguments: wire, timeoutSeconds: 30)
                let result = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: response)["result"] as? [String: Any])
                XCTAssertNotEqual(result["isError"] as? Bool, true, response.rawJSON)
                let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                let text = content.compactMap { $0["text"] as? String }.joined()
                return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], response.rawJSON)
            }
            let vm = window.agentModeViewModel
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspaceID, "This contract preserves its ordinary app-owned workspace placement")
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspaceID)
            let foregroundTab = window.promptManager.activeComposeTabID
            let foregroundDraft = window.promptManager.promptText
            XCTAssertNil(window.nsWindow, "The routed caller has no attached presentation window")
            let sentinel = try XCTUnwrap(window.workspaceManager.activeWorkspace?.composeTabs.first { $0.name == "Unopened contract sentinel" })
            XCTAssertNil(vm.sessions[sentinel.id], "The unrelated sentinel must start unhydrated")
            var laneIDs: [String] = []
            var laneTabs: [UUID] = []
            var nativeControllers: [MonitorFakeNativeController] = []
            for index in 0 ..< 2 {
                let created = try await call(MCPWindowToolName.agentSessionLink, [
                    "op": "create_lane", "role": "explore", "idempotency_key": "wire-contract-\(index)",
                    "message": "Return exactly LANE_OK."
                ])
                XCTAssertEqual(created["result"] as? String, "created", String(describing: created))
                XCTAssertTrue(["delivered", "queued"].contains(created["first_task"] as? String ?? ""))
                let id = try XCTUnwrap(created["session_id"] as? String)
                let sessionID = try XCTUnwrap(UUID(uuidString: id))
                laneCreated(sessionID)
                try await AsyncTestWait.waitUntil("the created lane reaches the workspace projection") {
                    window.workspaceManager.activeWorkspace?.composeTabs.contains { $0.activeAgentSessionID == sessionID } == true
                }
                let tab = try XCTUnwrap(window.workspaceManager.activeWorkspace?.composeTabs.first { $0.activeAgentSessionID == sessionID })
                laneIDs.append(id)
                laneTabs.append(tab.id)
                try await AsyncTestWait.waitUntil("one exact lane receives its first task", timeout: 25) {
                    guard let controller = controllers()[tab.id] else { return false }
                    return await controller.sentCount == 1
                }
                let controller = try XCTUnwrap(controllers()[tab.id])
                let sent = await controller.sentMessages
                XCTAssertEqual(sent.count, 1)
                XCTAssertTrue(sent[0].contains("Return exactly LANE_OK."))
                XCTAssertTrue(sent[0].contains("user_delegated_management"))
                nativeControllers.append(controller)
            }
            XCTAssertEqual(Set(laneIDs).count, 2)
            let initial = try await call(MCPWindowToolName.agentSessionLink, ["op": "poll", "session_ids": laneIDs])
            var rows = try XCTUnwrap(initial["targets"] as? [[String: Any]])
            XCTAssertEqual(rows.compactMap { $0["session_id"] as? String }, laneIDs)
            XCTAssertEqual(rows.compactMap { ($0["snapshot"] as? [String: Any])?["status"] as? String }, ["running", "running"])
            for controller in nativeControllers {
                await controller.completeLastTurn(text: "LANE_OK")
            }
            // Let both admitted lanes settle after the controlled providers finish their turns.
            let createdLaneTabs = laneTabs
            try await AsyncTestWait.waitUntil("both native replies settle through the production runner", timeout: 25) {
                await AgentSessionActor.run {
                    createdLaneTabs.allSatisfy { vm.test_session(for: $0)?.runState.isActive == false }
                }
            }
            for (timeout, expectedResult) in [(5, "changed"), (0, "timeout")] {
                let handles = try rows.map { try XCTUnwrap($0["wait_cursor"] as? String) }
                let waited = try await call(MCPWindowToolName.agentSessionLink, [
                    "op": "wait", "cursors": handles, "until": "change", "timeout_seconds": timeout
                ])
                XCTAssertEqual(waited["result"] as? String, expectedResult)
                rows = try XCTUnwrap(waited["targets"] as? [[String: Any]])
                XCTAssertEqual(rows.compactMap { $0["session_id"] as? String }, laneIDs)
                XCTAssertEqual(rows.compactMap { ($0["snapshot"] as? [String: Any])?["status"] as? String }, ["idle", "idle"])
            }
            for id in laneIDs {
                let transcript = try await call(MCPWindowToolName.agentSessionLink, ["op": "read", "session_id": id])
                let items = try XCTUnwrap(transcript["items"] as? [[String: Any]])
                XCTAssertTrue(items.contains {
                    $0["role"] as? String == "assistant" && ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "LANE_OK"
                }, "Assignment delivery is not proof of the controlled provider's assistant reply")
            }

            let expired = try await call(MCPWindowToolName.agentSessionLink, ["op": "wait", "cursors": ["w_contract_unissued"], "timeout_seconds": 0])
            XCTAssertEqual(expired["result"] as? String, "cursor_expired")
            let next = try XCTUnwrap(expired["next_call"] as? [String: Any])
            XCTAssertEqual(next["tool"] as? String, MCPWindowToolName.agentSessionLink)
            let listed = try await call(MCPWindowToolName.agentSessionLink, XCTUnwrap(next["arguments"] as? [String: Any]))
            let returnedItems = try XCTUnwrap(listed["items"] as? [[String: Any]])
            let recoveredID = try XCTUnwrap(returnedItems.first?["session_id"] as? String)
            let fresh = try await call(MCPWindowToolName.agentSessionLink, ["op": "poll", "session_id": recoveredID])
            var recoveredCursor = try XCTUnwrap(fresh["wait_cursor"] as? String)
            for _ in 0 ..< 2 {
                let waited = try await call(MCPWindowToolName.agentSessionLink, ["op": "wait", "cursors": [recoveredCursor], "timeout_seconds": 0])
                XCTAssertTrue(["changed", "timeout"].contains(waited["result"] as? String ?? ""))
                let targets = try XCTUnwrap(waited["targets"] as? [[String: Any]])
                XCTAssertEqual(targets.compactMap { $0["session_id"] as? String }, [recoveredID])
                recoveredCursor = try XCTUnwrap(targets.first?["wait_cursor"] as? String)
            }
            let scope = try await call(MCPWindowToolName.sessionAdmin, [
                "op": "request_scope", "kind": "workspace", "workspace": workspaceID.uuidString,
                "capabilities": ["observe", "organize"]
            ])
            XCTAssertEqual(scope["result"] as? String, "granted")
            let scopeID = try XCTUnwrap(scope["scope_id"] as? String)
            let activeWorkspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            vm.test_refreshSessionListCache(for: activeWorkspace)
            await vm.test_waitForSessionListCacheRefresh()
            for (id, group) in zip(laneIDs, ["Alpha", "Beta"]) {
                let grouped = try await call(MCPWindowToolName.sessionAdmin, ["op": "set_group", "targets": [id], "group": group])
                XCTAssertEqual(grouped["result"] as? String, "applied")
            }
            let discovery = try await call(MCPWindowToolName.sessionAdmin, ["op": "reorder_groups", "workspace": workspaceID.uuidString])
            XCTAssertEqual(discovery["result"] as? String, "order_required")
            XCTAssertEqual(discovery["current_groups"] as? [String], ["Alpha", "Beta"])
            let reorder = try XCTUnwrap(discovery["next_call"] as? [String: Any])
            XCTAssertEqual(reorder["tool"] as? String, MCPWindowToolName.sessionAdmin)
            let satisfied = try await call(MCPWindowToolName.sessionAdmin, XCTUnwrap(reorder["arguments"] as? [String: Any]))
            XCTAssertEqual(satisfied["result"] as? String, "applied")
            XCTAssertEqual(satisfied["state_satisfied"] as? Bool, true)
            XCTAssertEqual(satisfied["changed_count"] as? Int, 0)
            let cleared = try await call(MCPWindowToolName.sessionAdmin, ["op": "set_group", "targets": laneIDs, "group": ""])
            XCTAssertEqual(cleared["changed_count"] as? Int, 2)
            // The organizer changes the window's rows and schedules their canonical write.
            // Settle that write before exercising the retirement fence for unpublished lane edits.
            let workspaceManager = window.workspaceManager
            let groupSave = await workspaceManager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID)
            guard groupSave.acceptedForLifecycleAdmission else {
                return XCTFail("The lane group clears must publish before retirement: \(groupSave)")
            }
            let publishedWorkspace = await workspaceManager.durableWorkspaceForMutationReadback(workspaceID: workspaceID)
            let saved = try XCTUnwrap(publishedWorkspace)
            for tabID in laneTabs {
                let lane = try XCTUnwrap(saved.composeTabs.first { $0.id == tabID })
                XCTAssertNil(lane.sidebarGroup)
                XCTAssertNil(lane.sidebarGroupOrder)
            }
            // Idle is a presentation state. Retirement also requires the originating lane owner to settle.
            let laneEndpoints = try await AgentSessionActor.run {
                try createdLaneTabs.map { tabID in
                    try XCTUnwrap(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: tabID))
                }
            }
            WindowStatesManager.shared.syncAgentSessionLinksHostTopologySnapshot()
            let linksHost = WindowStatesManager.shared.agentSessionLinksHost
            try await AsyncTestWait.waitUntil("both lane owners are ready for retirement", timeout: 15) {
                await AgentSessionActor.run {
                    laneEndpoints.allSatisfy { linksHost.agentSessionLinkRetirementReadiness(endpoint: $0) }
                }
            }
            let store = AppDomainRuntimeComposition.shared.runtime.workspaceStore
            let presentation = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
            let beforeRetirement = presentation.projectionObservationStateForTesting.generation
            let peerPrompt = "Peer draft edited during retirement"
            let firstLaneID = try XCTUnwrap(laneIDs.first.flatMap(UUID.init(uuidString:)))
            let peerEditCommittedLock = OSAllocatedUnfairLock(initialState: false)
            let isSystemWorkspace = activeWorkspace.isSystemWorkspace
            let sentinelID = sentinel.id
            let restoreSaver: (() async -> Void)? = await AgentSessionActor.run {
                guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: firstLaneID, expectedWorkspaceID: workspaceID)
                else { return nil }
                let persistence = writer.scope.persistence
                let saver = persistence.saver
                if isSystemWorkspace {
                    let peer = DomainWorkspaceAuthorityClient(store: store, windowID: -1473)
                    persistence.saver = { payload, workspace, count in
                        if payload.id == firstLaneID, !peerEditCommittedLock.withLock({ $0 }) {
                            let snapshot = await peer.canonicalWorkspaceSnapshot(workspaceID)
                            let baseline = try XCTUnwrap(snapshot)
                            var changed = try JSONDecoder().decode(WorkspaceModel.self, from: baseline.document.documentBytes)
                            let sentinelIndex = try XCTUnwrap(changed.composeTabs.firstIndex { $0.id == sentinelID })
                            changed.composeTabs[sentinelIndex].promptText = peerPrompt
                            let written = try await peer.replaceWorkingFailClosed(
                                changed, fileURL: baseline.document.fileURL, expectedWorkspaceRevision: baseline.revisions.workingRevision
                            )
                            XCTAssertEqual(written.disposition, .applied)
                            peerEditCommittedLock.withLock { $0 = (written.disposition == .applied) }
                        }
                        return try await saver(payload, workspace, count)
                    }
                    writer.session.isDirty = true
                }
                return {
                    await AgentSessionActor.run {
                        persistence.saver = saver
                    }
                }
            }
            guard let restoreSaver else {
                return XCTFail("Retirement must start with an exact lane writer")
            }
            do {
                for id in laneIDs {
                    let retired = try await call(MCPWindowToolName.agentSessionLink, ["op": "retire_lane", "session_id": id])
                    XCTAssertEqual(retired["result"] as? String, "retired", "Retirement receipt: \(retired)")
                }
            } catch {
                await restoreSaver()
                throw error
            }
            await restoreSaver()
            let peerEditCommitted = peerEditCommittedLock.withLock { $0 }
            let catalog = await store.snapshot()
            let canonical = catalog.workspaces.first { $0.document.workspaceID == workspaceID }
            let archivedIDs = canonical?.document.metadata.agentIdentityClaims.filter { $0.location == .stashed }.map(\.tabID) ?? []
            XCTAssertTrue(Set(laneTabs).isSubset(of: archivedIDs), "The authority commits archive placement independently of the window")
            if activeWorkspace.isSystemWorkspace {
                XCTAssertTrue(peerEditCommitted, "The required lane save must cross a peer workspace write")
                let document = try XCTUnwrap(canonical?.document.documentBytes)
                let model = try JSONDecoder().decode(WorkspaceModel.self, from: document)
                XCTAssertEqual(model.composeTabs.first { $0.id == sentinel.id }?.promptText, peerPrompt)
            }
            let active = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            XCTAssertTrue(laneTabs.allSatisfy { id in active.stashedTabs.contains { $0.tab.id == id } })
            XCTAssertTrue(laneTabs.allSatisfy { id in !active.composeTabs.contains { $0.id == id } })
            let released = try await call(MCPWindowToolName.sessionAdmin, ["op": "release_scope", "scope_id": scopeID])
            XCTAssertEqual(released["result"] as? String, "released")
            let remaining = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observerID)
            XCTAssertTrue(remaining.items.isEmpty)
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspaceID, "The lane journey must preserve the selected workspace")
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspaceID)
            XCTAssertEqual(window.promptManager.activeComposeTabID, foregroundTab)
            XCTAssertEqual(window.promptManager.promptText, foregroundDraft)
            XCTAssertNil(window.nsWindow, "The tool journey must not attach a presentation window")
            if activeWorkspace.isSystemWorkspace {
                let observer = DomainWorkspaceProjectionObserver(bridge: presentation)
                let checkpoint = await observer.waitForProjection(
                    afterGeneration: beforeRetirement, through: catalog.publicationSequence
                )
                _ = try XCTUnwrap(checkpoint, "The window must apply the canonical catalog after lane retirement")
            }
            let finalSentinel = try XCTUnwrap(window.workspaceManager.activeWorkspace?.composeTabs.first { $0.id == sentinel.id })
            XCTAssertEqual(finalSentinel.name, sentinel.name)
            XCTAssertEqual(finalSentinel.promptText, activeWorkspace.isSystemWorkspace ? peerPrompt : sentinel.promptText)
            XCTAssertEqual(finalSentinel.activeAgentSessionID, sentinel.activeAgentSessionID)
            XCTAssertNil(vm.sessions[sentinel.id], "The unrelated sentinel must remain unhydrated")
        }

        private func assertCatalogRetry(
            _ response: PersistentMCPTestRPCResponse,
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws {
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(response.rawJSON.utf8)) as? [String: Any],
                response.rawJSON, file: file, line: line
            )
            XCTAssertEqual((object["id"] as? NSNumber)?.intValue, response.id, file: file, line: line)
            XCTAssertNil(object["result"], response.rawJSON, file: file, line: line)
            let error = try XCTUnwrap(object["error"] as? [String: Any], response.rawJSON, file: file, line: line)
            XCTAssertEqual((error["code"] as? NSNumber)?.intValue, -32603, response.rawJSON, file: file, line: line)
            XCTAssertEqual(
                (error["data"] as? [String: Any])?["detail"] as? String,
                "Tool catalog not ready. Please retry.",
                response.rawJSON, file: file, line: line
            )
        }

        private func exerciseLiveDiscovery(
            activate: Bool = false, inbound: Bool = false, originalQualificationFamilyABA: Bool = false,
            proofMutation: ProofMutation? = nil, contractJourney: Bool = false, withoutSelectingWorkspace: Bool = false,
            w0fProvider: AgentProviderKind? = nil,
            w2Probe: W2Probe? = nil, w3Ring: Bool = false, w4Display: Bool = false
        ) async throws {
            let originalFullAccess = OverseerGlobalAutoApprove.isEnabled
            if contractJourney { OverseerGlobalAutoApprove.isEnabled = { true } }
            defer { OverseerGlobalAutoApprove.isEnabled = originalFullAccess }
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let manager = ServerNetworkManager.shared
            let provider = HeldDiscoveryProvider()
            var laneControllers: [UUID: MonitorFakeNativeController] = [:]
            var laneConnections: [UUID] = []
            let runtime = AppDomainRuntimeComposition.shared.runtime
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = if contractJourney {
                WindowState(
                    domainRuntime: runtime, visibleAgentProviderResources: .live(),
                    mcpTransport: WindowState.sharedMCPService, visibleClaudeControllerFactory: { _, tabID, _, _ in
                        let controller = MonitorFakeNativeController { receipt in
                            let connection = try await MonitorFakeNativeController.installFixtureRoute(receipt, tabID: tabID)
                            laneConnections.append(connection)
                        }
                        laneControllers[tabID] = controller
                        return controller
                    }
                )
            } else {
                WindowState(domainRuntime: runtime)
            }
            WindowStatesManager.shared.registerWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
            let bridge = await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared }
            let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
            let codexRecorder = LifecycleRecorder()
            let codex = LifecycleNoopCodexController(recorder: codexRecorder)
            let clientName = w0fProvider == .codexExec ? AgentProviderKind.codexMCPClientID : AgentProviderKind.claudeMCPClientID
            let w0fKind = w0fProvider ?? .claudeCode
            let runID = UUID()
            var transport: PersistentMCPTestEndpoint?
            var heldPolicy: MCPRunRoutingCleanupReceipt?
            let productionWireAdmission = contractJourney || w2Probe?.usesPhysicalWake == true
            var grant: DomainAgentSessionLinkReference?
            let catalogGate = DiscoveryCatalogGate()
            let disabledCatalogGate = DiscoveryCatalogGate()
            let qualificationGate = DiscoveryCatalogGate()
            var pendingBootstrap: Task<PersistentMCPTestRPCResponse, Error>?
            let unrelatedRunID = UUID()
            let unrelatedClientName = "proof-unrelated-\(UUID())"
            var unrelatedTransport: PersistentMCPTestEndpoint?
            var catalogDisabledForTesting = false
            var delayedCatalog: Task<PersistentMCPTestRPCResponse, Error>?
            var fixtureWorkspaceID: UUID?
            var fixtureStorageDirectory: URL?
            var runRouteID = window.windowID
            var initialSystemWorkspace: WorkspaceModel?
            var initialSystemStorage: DomainWorkspaceSnapshot?
            var initialSystemFixtureSessions: [UUID] = []
            let cleanup: @MainActor () async -> Void = {
                await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                await manager.debugSetAfterBecomeOverseerProofRegistrationForTesting(nil)
                await qualificationGate.release()
                _ = await pendingBootstrap?.result
                await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.becomeOverseer, operation: nil)
                await catalogGate.release()
                await disabledCatalogGate.release()
                _ = await delayedCatalog?.result
                if catalogDisabledForTesting { await manager.setEnabled(true) }
                if let grant { await bridge.revokeLink(linkID: grant.linkID, generation: grant.generation) }
                await provider.shutdown()
                for controller in laneControllers.values {
                    await controller.shutdown()
                }
                for connectionID in laneConnections {
                    await manager.debugRemoveConnection(connectionID)
                }
                if productionWireAdmission {
                    await manager.clearExpectedAgentPID(getpid(), for: clientName, runID: runID, registration: heldPolicy)
                }
                if let unrelatedTransport {
                    unrelatedTransport.client.close()
                    await unrelatedTransport.connectionManager.stop()
                    await manager.debugRemoveConnection(unrelatedTransport.connectionID)
                }
                if case .unrelatedRoute? = proofMutation {
                    await manager.clearClientConnectionPolicy(for: unrelatedClientName, windowID: window.windowID, runID: unrelatedRunID)
                    await manager.cleanupRunRoutingState(for: unrelatedRunID, windowID: window.windowID)
                }
                if let transport {
                    transport.client.close()
                    await transport.connectionManager.stop()
                    await manager.debugRemoveConnection(transport.connectionID)
                }
                await manager.clearClientConnectionPolicy(for: clientName, windowID: runRouteID, runID: runID)
                await manager.cleanupRunRoutingState(for: runID, windowID: runRouteID)
                let cleanupViewModel = window.agentModeViewModel
                await AgentSessionActor.run {
                    cleanupViewModel.test_runtimeHost.route.test_afterExpectedPIDPolicyArmed = nil
                    cleanupViewModel.test_runtimeHost.route.test_existingProcessForBootstrap = nil
                }
                await window.agentModeViewModel.test_retireAndCancelFixture()
                await window.tearDown()
                if let initialSystemWorkspace, let initialSystemStorage {
                    let client = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: window.windowID)
                    for sessionID in initialSystemFixtureSessions {
                        do {
                            try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: initialSystemWorkspace)
                            let remaining = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: initialSystemWorkspace)
                            XCTAssertNil(remaining, "Fixture session must be removed from storage")
                        } catch {
                            XCTFail("Fixture session cleanup failed: \(error)")
                        }
                    }
                    do {
                        let fileURL = window.workspaceManager.workspaceFileURL(for: initialSystemWorkspace)
                        let currentValue = await client.canonicalWorkspaceSnapshot(initialSystemWorkspace.id)
                        let current = try XCTUnwrap(currentValue)
                        if current.document.contentDigest != initialSystemStorage.document.contentDigest || current.revisions.dirtyRevision != nil {
                            let restore = try await client.saveFailClosed(
                                initialSystemStorage.document,
                                expectedWorkspaceRevision: current.revisions.workingRevision,
                                expectedContentDigest: current.document.contentDigest
                            )
                            let restored = try XCTUnwrap(restore.finalOutcome)
                            XCTAssertTrue(
                                restored.disposition == .applied || restored.disposition == .unchanged,
                                "Restore only the pre-existing system workspace document: \(restored)"
                            )
                        }
                        let maybeRestoredSnapshot = await client.canonicalWorkspaceSnapshot(initialSystemWorkspace.id)
                        let restoredSnapshot = try XCTUnwrap(maybeRestoredSnapshot)
                        XCTAssertEqual(try Data(contentsOf: fileURL), restoredSnapshot.document.documentBytes)
                        let decoded = try await WorkspaceFileDecodeCache.shared.documentPreparation.decode([restoredSnapshot])
                        let restoredWorkspace = try XCTUnwrap(decoded.models[initialSystemWorkspace.id])
                        XCTAssertEqual(restoredWorkspace.composeTabs, initialSystemWorkspace.composeTabs)
                        XCTAssertEqual(restoredWorkspace.stashedTabs, initialSystemWorkspace.stashedTabs)
                        XCTAssertEqual(restoredWorkspace.activeComposeTabID, initialSystemWorkspace.activeComposeTabID)
                    } catch {
                        XCTFail("System-workspace fixture cleanup failed: \(error)")
                    }
                }
                if let fixtureWorkspaceID {
                    let client = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: window.windowID)
                    let deleted = await client.delete(workspaceID: fixtureWorkspaceID, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                    XCTAssertEqual(deleted.disposition, .applied, "Fixture-owned canonical workspace must be deleted")
                }
                if let fixtureStorageDirectory, FileManager.default.fileExists(atPath: fixtureStorageDirectory.path) {
                    do {
                        try FileManager.default.removeItem(at: fixtureStorageDirectory)
                    } catch {
                        XCTFail("Fixture storage cleanup failed: \(error)")
                    }
                }
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            do {
                let windowToolsEnabled = await window.mcpServer.setWindowToolsEnabled(true)
                XCTAssertTrue(windowToolsEnabled, "Window MCP catalog must register cleanly through the independent host route")
                await window.workspaceManager.awaitInitialized()
                let observerTab = UUID()
                let targetTab = UUID()
                let observerID = UUID()
                let targetID = UUID()
                var workspace: WorkspaceModel
                let client = DomainWorkspaceAuthorityClient(store: AppDomainRuntimeComposition.shared.runtime.workspaceStore, windowID: window.windowID)
                if withoutSelectingWorkspace {
                    await window.workspaceManager.waitUntilPostSwitchGitDataLoadComplete()
                    let selectedID = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
                    let snapshotValue = await client.canonicalWorkspaceSnapshot(selectedID)
                    let snapshot = try XCTUnwrap(snapshotValue, "The ordinary startup selection must have canonical authority")
                    workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
                    XCTAssertEqual(workspace.id, selectedID)
                    XCTAssertNil(snapshot.revisions.dirtyRevision)
                    let fixtureNames: Set = ["User-created planning chat", "Harmless idle target", "Unopened contract sentinel"]
                    guard workspace.isSystemWorkspace,
                          !workspace.composeTabs.contains(where: { fixtureNames.contains($0.name) }),
                          !workspace.stashedTabs.contains(where: { fixtureNames.contains($0.tab.name) })
                    else {
                        throw MCPError.internalError("Expected an initialized System workspace without leftover contract fixture tabs")
                    }
                    initialSystemWorkspace = workspace
                    initialSystemStorage = snapshot
                } else {
                    workspace = WorkspaceModel(name: "Live discovery", repoPaths: [])
                }
                if !withoutSelectingWorkspace {
                    fixtureStorageDirectory = window.workspaceManager.workspaceFileURL(for: workspace).deletingLastPathComponent()
                }
                let fixtureTabs = [
                    ComposeTabState(id: observerTab, name: "User-created planning chat", activeAgentSessionID: observerID),
                    ComposeTabState(id: targetTab, name: "Harmless idle target", activeAgentSessionID: targetID)
                ]
                workspace.composeTabs = withoutSelectingWorkspace ? workspace.composeTabs + fixtureTabs : fixtureTabs
                if contractJourney {
                    workspace.composeTabs.append(ComposeTabState(
                        name: "Unopened contract sentinel", activeAgentSessionID: UUID(),
                        promptText: "Unrelated sentinel draft"
                    ))
                }
                workspace.activeComposeTabID = observerTab
                // Restoration must earn both runtime readiness and owner-valid placement metadata.
                // A fabricated loaded latch has no index row until an unrelated debounced save wins.
                let ownedTabs = workspace.composeTabs.filter { tab in
                    initialSystemWorkspace?.composeTabs.contains(where: { $0.id == tab.id }) != true
                }
                if withoutSelectingWorkspace { initialSystemFixtureSessions = ownedTabs.compactMap(\.activeAgentSessionID) }
                for tab in ownedTabs {
                    let payload = try AgentSession(
                        id: XCTUnwrap(tab.activeAgentSessionID), workspaceID: workspace.id,
                        composeTabID: tab.id, name: tab.name, agentKind: w0fKind.rawValue,
                        autoWakeOnOversightUpdates: false
                    )
                    _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
                }
                let created: DomainCommandOutcome
                if let initialSystemStorage {
                    let proposal = try await client.saveFailClosed(
                        workspace, fileURL: initialSystemStorage.document.fileURL,
                        expectedWorkspaceRevision: initialSystemStorage.revisions.workingRevision,
                        expectedContentDigest: initialSystemStorage.document.contentDigest
                    )
                    created = try XCTUnwrap(proposal.finalOutcome)
                } else {
                    created = try await client.create(workspace, fileURL: window.workspaceManager.workspaceFileURL(for: workspace))
                }
                guard created.disposition == .applied else {
                    throw MCPError.internalError("Discovery fixture workspace creation failed: \(created.diagnostic ?? created.disposition.rawValue)")
                }
                if !withoutSelectingWorkspace { fixtureWorkspaceID = workspace.id }
                let presentation = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                let refreshed = await presentation.refreshForAgentAdmission()
                XCTAssertTrue(refreshed)
                if !withoutSelectingWorkspace {
                    let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
                    guard switched.didSwitch else {
                        throw MCPError.internalError("Contract workspace switch failed")
                    }
                }
                let vm = window.agentModeViewModel
                await vm.test_ensureRuntimeBootstrapped()
                let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                XCTAssertTrue(adopted)
                window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                let initialWorkspaceID = window.workspaceManager.activeWorkspaceID
                let initialTabID = window.promptManager.activeComposeTabID
                let initialDraft = window.promptManager.promptText
                if contractJourney {
                    XCTAssertEqual(initialWorkspaceID, workspace.id)
                    if withoutSelectingWorkspace {
                        XCTAssertEqual(initialWorkspaceID, initialSystemWorkspace?.id, "No workspace selection is required after ordinary app initialization")
                    }
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspace.id)
                    XCTAssertNil(window.nsWindow, "Fixture setup routes a workspace without attaching an NSWindow")
                    // The observer represents an already-active Agent Mode session. Enter through
                    // the real UI lifecycle and wait for its ordinary workspace-switch fence.
                    vm.setAgentModeActive(true)
                    try await AsyncTestWait.waitUntil("Agent Mode workspace restoration settles") {
                        !vm.workspaceSwitchInFlight
                    }
                    let activeAdoption = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                    XCTAssertTrue(activeAdoption, "Agent Mode must settle the ordinary workspace activation before binding")
                    await vm.test_waitForSessionListCacheRefresh()
                    XCTAssertEqual(window.workspaceManager.activeWorkspaceID, initialWorkspaceID)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, initialTabID)
                    XCTAssertEqual(window.promptManager.promptText, initialDraft)
                }
                let observer = await vm.ensureSessionReady(tabID: observerTab, reconnectActiveProviders: false)
                let target = await vm.ensureSessionReady(tabID: targetTab, reconnectActiveProviders: false)
                if contractJourney {
                    try vm.test_refreshSessionListCache(for: XCTUnwrap(window.workspaceManager.activeWorkspace))
                    await vm.test_waitForSessionListCacheRefresh()
                }
                for (session, expectedID) in [(observer, observerID), (target, targetID)] {
                    let state = await AgentSessionActor.run {
                        let projector = SpawnProvenanceDelegationMembershipProjector.production(worktreeOwnership: bridge.worktreeOwnership)
                        return (
                            activeID: session.activeAgentSessionID,
                            selectedAgent: session.selectedAgent,
                            isAuthoritative: session.qualifiedRestorationReadiness.isAuthoritative,
                            pointResolution: projector.pointResolutionState(for: expectedID),
                            hasConflict: projector.authorityConflictInAncestry(of: expectedID)
                        )
                    }
                    XCTAssertEqual(state.activeID, expectedID)
                    XCTAssertEqual(state.selectedAgent, w0fKind)
                    XCTAssertTrue(state.isAuthoritative)
                    XCTAssertEqual(vm.ownerValidatedSessionIndex[expectedID]?.tabID, session.tabID)
                    XCTAssertEqual(state.pointResolution, .unique)
                    XCTAssertFalse(state.hasConflict)
                }
                let endpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: observerTab)
                runRouteID = endpoint.windowID
                let initialObserverState = await AgentSessionActor.run {
                    (
                        routeID: vm.test_runtimeHost.routeID,
                        parentSessionID: observer.parentSessionID,
                        isMCPOriginated: observer.isMCPOriginated,
                        hasMCPControlContext: observer.mcpControlContext != nil
                    )
                }
                XCTAssertEqual(initialObserverState.routeID, runRouteID)
                XCTAssertNil(initialObserverState.parentSessionID)
                XCTAssertFalse(initialObserverState.isMCPOriginated)
                XCTAssertFalse(initialObserverState.hasMCPControlContext)
                XCTAssertFalse(vm.isMCPControlled(tabID: observerTab))
                let initialLinks = await authority.links(forObserver: observerID)
                XCTAssertTrue(initialLinks.items.isEmpty)
                if inbound {
                    guard case .added = await bridge.addMonitorLink(observerSessionID: targetID, rawTargetSessionID: observerID.uuidString) else {
                        throw DiscoveryFailure.overseeRefused
                    }
                    let links = await authority.links(forObserver: targetID)
                    let link = try XCTUnwrap(links.items.first)
                    grant = .init(linkID: link.linkID, generation: link.generation)
                }

                await AgentSessionActor.run {
                    observer.installRunID(runID)
                    if w0fProvider == .codexExec {
                        observer.codexController = codex
                    } else {
                        observer.claudeController = provider
                    }
                }
                if w0fProvider == .codexExec {
                    _ = try await codex.startOrResume(existing: nil, baseInstructions: "")
                    _ = try await codex.startUserTurn(text: "", attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil)
                }
                let (catalogAttempt, routingOwner, originatingContextSource) = await AgentSessionActor.run {
                    observer.runState = .running
                    let attempt = observer.beginRunAttempt(source: "held-provider-route")
                    let origin = vm.test_runtimeHost
                    let routingOwner = origin.workspaceActivation == nil ? nil : origin.route
                    let contextSource = routingOwner == nil ? nil : origin.originatingContextSource
                    return (attempt, routingOwner, contextSource)
                }
                // Install the ordinary restricted Agent policy BEFORE initialize/tools/list. This
                // transport is never an external unrestricted caller that is converted after the fact.
                let policyReceipt = await manager.installClientConnectionPolicy(
                    for: clientName, windowID: runRouteID,
                    restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                    reason: "Live Oversee discovery regression", ttl: 60, tabID: observerTab,
                    runID: runID, additionalTools: nil, purpose: .agentModeRun,
                    taskLabelKind: nil, allowsAgentExternalControlTools: false, requiresExpectedAgentPID: productionWireAdmission,
                    routingOwner: routingOwner,
                    originatingContextSource: originatingContextSource
                )
                let registration = try XCTUnwrap(policyReceipt, "The held provider must have originating route admission")
                heldPolicy = routingOwner == nil ? nil : registration
                await manager.setEnabled(true)
                let peerPID = getpid()
                if productionWireAdmission {
                    await manager.registerExpectedAgentPID(peerPID, for: clientName, runID: runID, registration: heldPolicy)
                }
                let connection = try await PersistentMCPTestEndpoint.make(
                    label: "held-provider", networkManager: manager,
                    clientName: clientName, useProductionAgentAdmission: productionWireAdmission,
                    requiredToolNames: [MCPWindowToolName.readFile]
                )
                transport = connection
                await provider.attach(connection)
                if w2Probe?.usesPhysicalWake == true {
                    let committed = await manager.isRunRouteAuthoritativelyCommitted(
                        runID: runID, windowID: runRouteID, tabID: observerTab,
                        expectedAgentPID: peerPID, registration: registration
                    )
                    XCTAssertTrue(committed, "A physical wake starts from the initial PID-verified Agent socket")
                    let retainedCleanup = await provider.retainRoutingCleanup(registration)
                    XCTAssertTrue(retainedCleanup)
                    let exactRouteID = runRouteID
                    await AgentSessionActor.run {
                        let origin = vm.test_runtimeHost
                        origin.route.test_existingProcessForBootstrap = { spec in
                            guard spec.runID == runID, spec.windowID == exactRouteID, spec.tabID == observerTab,
                                  await manager.isRunRouteAuthoritativelyCommitted(
                                      runID: runID, windowID: exactRouteID, tabID: observerTab,
                                      expectedAgentPID: peerPID, registration: registration
                                  ) else { return nil }
                            return .init(receipt: registration, pid: peerPID)
                        }
                        origin.route.test_afterExpectedPIDPolicyArmed = { spec, currentReceipt in
                            guard spec.runID == runID, spec.windowID == exactRouteID, spec.tabID == observerTab,
                                  await manager.isRunRouteAuthoritativelyCommitted(
                                      runID: runID, windowID: exactRouteID, tabID: observerTab,
                                      expectedAgentPID: peerPID, registration: currentReceipt
                                  ) else { return false }
                            do {
                                let currentConnection = try await provider.currentConnection()
                                XCTAssertEqual(currentConnection.connectionID, connection.connectionID, "Catalog renewal must keep the admitted pipe")
                                _ = try await provider.listTools()
                                return true
                            } catch {
                                XCTFail("Renewed pipe did not return a fresh current catalog: \(error)")
                                return false
                            }
                        }
                    }
                }
                let turnID = try await provider.sendUserMessage("Hold this synthetic turn until the test releases it.")
                let heldTurn = await provider.heldTurnSnapshot
                XCTAssertEqual(heldTurn.activeTurnID, turnID)
                let before = try await provider.listTools()
                XCTAssertEqual(before.contains(MCPWindowToolName.agentSessionLink), inbound || contractJourney)
                XCTAssertTrue(before.contains(MCPWindowToolName.becomeOverseer), "Inbound discovery requests no additional authority")
                let beforeDefinitions = try await provider.definitions(wireCaptureName: inbound ? "inbound-before" : (activate ? "activation-before" : "grant-before"))
                try DiscoveryArtifactCapture.write(beforeDefinitions, name: inbound ? "inbound-before" : (activate ? "activation-before" : "grant-before"))
                if inbound {
                    let reduced = try XCTUnwrap(beforeDefinitions.first { $0["name"] as? String == MCPWindowToolName.agentSessionLink })
                    XCTAssertEqual(DiscoveryArtifactCapture.operations(reduced), ["list", "set_waiting_on", "request_attention", "message_overseer", "message", "create_lane"])
                }
                let policy = await manager.debugConnectionPolicyState(for: connection.connectionID)
                XCTAssertEqual(policy.purpose, .agentModeRun)
                XCTAssertEqual(policy.windowID, runRouteID)
                XCTAssertEqual(policy.restrictedTools, AgentModeMCPToolPolicy.restrictedTools)
                let routeBefore = await manager.authoritativeRunCatalogRouteToken(runID: runID, windowID: runRouteID, tabID: observerTab)
                let route = try XCTUnwrap(routeBefore)
                XCTAssertEqual(route.connectionID, connection.connectionID)
                XCTAssertEqual(route.observerEndpoint, endpoint)
                let boundConnectionID = await AgentSessionActor.run {
                    vm.test_runtimeHost.route.runRouteBindings.connectionID(forRunID: runID)
                }
                XCTAssertEqual(boundConnectionID, connection.connectionID)

                if contractJourney {
                    XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspace.id)
                    let activation = try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: [:])
                    let activated = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: activation)["result"] as? [String: Any])
                    XCTAssertNotEqual(activated["isError"] as? Bool, true, activation.rawJSON)
                    let hasActivation = await AgentSessionActor.run { observer.oversight.overseerActivation != nil }
                    XCTAssertTrue(hasActivation)
                    let noLinks = await authority.links(forObserver: observerID)
                    XCTAssertTrue(noLinks.items.isEmpty, "Bootstrap grants no target authority")
                    let refreshed = try await provider.listTools()
                    XCTAssertTrue(refreshed.contains(MCPWindowToolName.agentSessionLink))
                    try await exerciseTwoLaneContractInRoutedWorkspace(
                        connection: connection, window: window, observerID: observerID, workspaceID: workspace.id,
                        laneCreated: { if withoutSelectingWorkspace { initialSystemFixtureSessions.append($0) } },
                        controllers: { laneControllers }
                    )
                    XCTAssertEqual(window.workspaceManager.activeWorkspaceID, initialWorkspaceID)
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.id, workspace.id)
                    XCTAssertEqual(window.promptManager.activeComposeTabID, initialTabID)
                    XCTAssertEqual(window.promptManager.promptText, initialDraft)
                    let finalTurn = await provider.heldTurnSnapshot
                    XCTAssertEqual(finalTurn, heldTurn)
                    await cleanup()
                    return
                }

                if originalQualificationFamilyABA || proofMutation != nil {
                    let registered = expectation(description: "Exact observed proof registered before async qualification")
                    await manager.debugSetAfterBecomeOverseerProofRegistrationForTesting { _, sampledEndpoint in
                        guard sampledEndpoint == endpoint else { return }
                        registered.fulfill()
                        await qualificationGate.hold()
                    }
                    pendingBootstrap = Task {
                        try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: [:], timeoutSeconds: 5)
                    }
                    await fulfillment(of: [registered], timeout: 2)
                    if let proofMutation {
                        switch proofMutation {
                        case .unrelatedRoute:
                            await AgentSessionActor.run { target.installRunID(unrelatedRunID) }
                            await manager.installClientConnectionPolicy(
                                for: unrelatedClientName, windowID: window.windowID,
                                restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                                reason: "Unrelated route churn while bootstrap is parked", ttl: 60, tabID: targetTab,
                                runID: unrelatedRunID, additionalTools: nil, purpose: .agentModeRun,
                                taskLabelKind: nil, allowsAgentExternalControlTools: false
                            )
                            let unrelated = try await PersistentMCPTestEndpoint.make(
                                label: "unrelated-proof-route", networkManager: manager,
                                clientName: unrelatedClientName, requiredToolNames: [MCPWindowToolName.readFile]
                            )
                            unrelatedTransport = unrelated
                            let unrelatedPolicy = await manager.debugConnectionPolicyState(for: unrelated.connectionID)
                            XCTAssertEqual(unrelatedPolicy.purpose, .agentModeRun)
                            XCTAssertEqual(unrelatedPolicy.windowID, window.windowID)
                            unrelated.client.close()
                            await unrelated.connectionManager.stop()
                            await manager.debugRemoveConnection(unrelated.connectionID)
                            unrelatedTransport = nil
                            await manager.clearClientConnectionPolicy(for: unrelatedClientName, windowID: window.windowID, runID: unrelatedRunID)
                            await manager.cleanupRunRoutingState(for: unrelatedRunID, windowID: window.windowID)
                        case .exactConnectionPolicyABA:
                            await manager.debugSetAdditionalTools(
                                for: connection.connectionID, additionalTools: policy.additionalTools.union([MCPWindowToolName.getFileTree])
                            )
                            await manager.debugSetAdditionalTools(for: connection.connectionID, additionalTools: policy.additionalTools)
                            let restored = await manager.debugConnectionPolicyState(for: connection.connectionID)
                            XCTAssertEqual(restored.additionalTools, policy.additionalTools)
                        }
                        let routeAfter = await manager.authoritativeRunCatalogRouteToken(runID: runID, windowID: runRouteID, tabID: observerTab)
                        XCTAssertEqual(routeAfter, route, "The original exact route remains current; policy ABA must still revoke its old proof")
                        let policyAfter = await manager.debugConnectionPolicyState(for: connection.connectionID)
                        XCTAssertEqual(policyAfter.restrictedTools, policy.restrictedTools)
                        XCTAssertEqual(policyAfter.additionalTools, policy.additionalTools)
                        XCTAssertEqual(policyAfter.purpose, policy.purpose)
                        XCTAssertEqual(policyAfter.windowID, policy.windowID)
                        await manager.debugSetAfterBecomeOverseerProofRegistrationForTesting(nil)
                        await qualificationGate.release()
                        let response = try await XCTUnwrap(pendingBootstrap).value
                        let result = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: response)["result"] as? [String: Any])
                        let links = await authority.links(forObserver: observerID)
                        XCTAssertTrue(links.items.isEmpty, "Bootstrap never manufactures a link")
                        let hasActivation = await AgentSessionActor.run { observer.oversight.overseerActivation != nil }
                        switch proofMutation {
                        case .unrelatedRoute:
                            XCTAssertNotEqual(result["isError"] as? Bool, true, "Unrelated connection/run churn must not revoke this invocation: \(response.rawJSON)")
                            XCTAssertTrue(hasActivation)
                            let tools = try await provider.listTools()
                            XCTAssertTrue(tools.contains(MCPWindowToolName.agentSessionLink))
                            XCTAssertTrue(tools.contains(MCPWindowToolName.becomeOverseer), "Targeted bootstrap remains available after activation")
                        case .exactConnectionPolicyABA:
                            XCTAssertEqual(result["isError"] as? Bool, true, "Exact-connection policy ABA must latch revocation: \(response.rawJSON)")
                            XCTAssertFalse(hasActivation)
                        }
                        await cleanup()
                        return
                    }
                    let store = ToolAvailabilityStore.shared
                    let beforeDisabled = store.disabledTools
                    let beforePersisted = UserDefaults.standard.object(forKey: "mcp.disabledTools") as? [String]
                    XCTAssertTrue(store.isEnabled(MCPWindowToolName.agentSessionLink))
                    var disabledProposals: [Bool] = []
                    let availabilityProbe = store.$disabledTools.sink { names in
                        disabledProposals.append(names.contains(MCPWindowToolName.agentSessionLink))
                    }
                    defer { availabilityProbe.cancel() }
                    // Keep the original RED schedule's gate after registry insertion. Observation
                    // now precedes the first network check, so this withdrawal must already be latched.
                    // Use real @Published mutations without defaults or delayed broadcast work.
                    store.debugDisableAndReenableWithoutPersistenceForTesting(MCPWindowToolName.agentSessionLink)
                    XCTAssertEqual(disabledProposals, [false, true, false], "Withdrawal and restoration both completed during registered proof qualification")
                    XCTAssertEqual(store.disabledTools, beforeDisabled)
                    XCTAssertEqual(UserDefaults.standard.object(forKey: "mcp.disabledTools") as? [String], beforePersisted)
                    await manager.debugSetAfterBecomeOverseerProofRegistrationForTesting(nil)
                    await qualificationGate.release()
                    let response = try await XCTUnwrap(pendingBootstrap).value
                    let result = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: response)["result"] as? [String: Any])
                    let links = await authority.links(forObserver: observerID)
                    XCTAssertTrue(links.items.isEmpty, "Bootstrap must never manufacture a link")
                    XCTAssertEqual(result["isError"] as? Bool, true, "Original invocation crossed a family withdrawal during qualification: \(response.rawJSON)")
                    let hasActivationAfterABA = await AgentSessionActor.run { observer.oversight.overseerActivation != nil }
                    XCTAssertFalse(hasActivationAfterABA, "Disable/re-enable at the original qualification gate must invalidate the invocation")
                    await cleanup()
                    return
                }

                if activate {
                    // Network-owner proof test through a real admitted invocation, before opt-in.
                    // The override only tests the commit fence; it never activates or invents grants.
                    await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.becomeOverseer) {
                        let invocation = try MCPInvocationContextBridge.require(
                            toolName: MCPWindowToolName.becomeOverseer, expectedWindowID: endpoint.windowID
                        )
                        let observed = await MCPBecomeOverseerActivationProof.prepareObservingFamily(
                            invocation: invocation, endpoint: endpoint
                        )
                        let observedProof = try XCTUnwrap(observed)
                        let issued = await manager.issueBecomeOverseerActivationProof(
                            invocation: invocation, endpoint: endpoint, observedProof: observedProof
                        )
                        let proof = try XCTUnwrap(issued)
                        await manager.setEnabled(false)
                        await manager.setEnabled(true)
                        let committed = await proof.commitIfCurrent(invocation: invocation, endpoint: endpoint) { true }
                        proof.invalidate()
                        return .object(["committed": .bool(committed)])
                    }
                    let deniedCommit = try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: ["_rawJSON": true], timeoutSeconds: 2)
                    await manager.debugSetResolvedToolOperationOverride(toolName: MCPWindowToolName.becomeOverseer, operation: nil)
                    let object = try MCPExportWatchdogIntegrationTests.responseObject(from: deniedCommit)
                    let result = try XCTUnwrap(object["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true, deniedCommit.rawJSON)
                    let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                    let text = content.compactMap { $0["text"] as? String }.joined()
                    let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                    XCTAssertEqual(payload["committed"] as? Bool, false, "Global disable/re-enable must not resurrect the synchronous commit fence")
                    let hasActivationAfterDenied = await AgentSessionActor.run { observer.oversight.overseerActivation != nil }
                    XCTAssertFalse(hasActivationAfterDenied)
                    let noLinks = await authority.links(forObserver: observerID)
                    XCTAssertTrue(noLinks.items.isEmpty)
                }

                let received = expectation(description: "Actual tools/list_changed frame on the provider's socket")
                received.assertForOverFulfill = false
                let frames = DiscoveryNotificationFrames()
                connection.client.observeNotifications { data in
                    if frames.captureListChanged(data) { received.fulfill() }
                }
                if activate {
                    let paused = expectation(description: "tools/list sampled bootstrap before activation")
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting {
                        await catalogGate.hold { paused.fulfill() }
                    }
                    delayedCatalog = Task { try await connection.client.request(method: "tools/list", params: [:], timeoutSeconds: 2) }
                    await fulfillment(of: [paused], timeout: 2)
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                }
                // Catalog/activation requests and notification waits retain their two-second watchdogs.
                // Prove refresh is independent of turn completion and the deliberately held catalog
                // response; aggregate elapsed time also includes their serial setup and actor hops.
                let clock = ContinuousClock()
                let start = clock.now
                var expectedTargetID = targetID
                if activate {
                    let response = try await connection.callTool(name: MCPWindowToolName.becomeOverseer, arguments: [:], timeoutSeconds: 2)
                    let result = try XCTUnwrap(try MCPExportWatchdogIntegrationTests.responseObject(from: response)["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true, response.rawJSON)
                    let noLinks = await authority.links(forObserver: observerID)
                    XCTAssertTrue(noLinks.items.isEmpty, "Activation manufactures no grants")
                    let hasActivation = await AgentSessionActor.run { observer.oversight.overseerActivation != nil }
                    XCTAssertTrue(hasActivation)
                } else if !inbound {
                    let added = await bridge.addMonitorLink(observerSessionID: observerID, rawTargetSessionID: targetID.uuidString)
                    guard case .added = added else {
                        XCTFail("Real user Oversee Add failed: \(added)")
                        throw DiscoveryFailure.overseeRefused
                    }
                }
                if inbound {
                    window.apiSettingsViewModel.isClaudeCodeConnected = true
                    try await AsyncTestWait.waitUntil("fixture destination availability") { window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable }
                    AgentModelCatalogRuntime.shared.record([AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
                    defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                    let created = try await connection.callTool(name: MCPWindowToolName.agentSessionLink, arguments: ["op": "create_lane", "model_id": "claudeCode:sonnet:high", "idempotency_key": "discovery-first-lane", "session_name": "Harmless created lane", "_rawJSON": true], timeoutSeconds: 10)
                    let object = try MCPExportWatchdogIntegrationTests.responseObject(from: created)
                    let result = try XCTUnwrap(object["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true, created.rawJSON)
                    let createdContent = try XCTUnwrap(result["content"] as? [[String: Any]])
                    let createdText = createdContent.compactMap { $0["text"] as? String }.joined()
                    let createdReceipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(createdText.utf8)) as? [String: Any])
                    XCTAssertEqual(createdReceipt["result"] as? String, "created", created.rawJSON)
                    XCTAssertEqual(createdReceipt["linked"] as? Bool, true, created.rawJSON)
                    let inventory = await authority.links(forObserver: observerID)
                    expectedTargetID = try XCTUnwrap(inventory.items.first?.targetSessionID)
                    let hasActivationAfterInbound = await AgentSessionActor.run { observer.oversight.overseerActivation != nil }
                    XCTAssertFalse(hasActivationAfterInbound, "Inbound creation needs no bootstrap")
                }
                let inventory = await authority.links(forObserver: observerID)
                let item = inventory.items.first { $0.targetSessionID == expectedTargetID }
                if let item, !inbound { grant = DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation) }
                await fulfillment(of: [received], timeout: 2)
                XCTAssertFalse(frames.snapshot.isEmpty)
                let turnAtNotification = await provider.heldTurnSnapshot
                XCTAssertEqual(turnAtNotification, heldTurn, "Discovery must notify without interrupting, restarting, or completing the held turn")
                if activate {
                    let staleCatalogIsHeld = await catalogGate.isHeld
                    XCTAssertTrue(staleCatalogIsHeld, "The real notification must arrive before the older tools/list response is released")
                    let activationObservation = await manager.debugRunCatalogProjection(for: runID)
                    let activationProjection = try XCTUnwrap(activationObservation)
                    XCTAssertEqual(activationProjection.routeToken, route)
                    XCTAssertFalse(activationProjection.isReady, "Activation without links must not certify readiness")
                    XCTAssertNotNil(activationProjection.expectedSurface, "Repair needs the live expected fingerprint")
                    XCTAssertNotNil(activationProjection.returnedSurface, "Repair needs the last returned fingerprint")
                    XCTAssertNotEqual(activationProjection.expectedSurface, activationProjection.returnedSurface)
                    XCTAssertTrue(AgentSessionLinkCodexCatalogRepair.isStuckProjection(activationProjection))

                    await catalogGate.release()
                    let rejected = try await XCTUnwrap(delayedCatalog).value
                    try assertCatalogRetry(rejected)
                    let afterRejection = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(afterRejection, activationObservation, "A rejected list must preserve the exact activation projection")
                }
                if w0fProvider != nil { await bridge.test_settleProjections() }
                let after = try await provider.listTools()
                let visibleElapsed = start.duration(to: clock.now)
                let turnAtVisibleCatalog = await provider.heldTurnSnapshot
                XCTAssertEqual(turnAtVisibleCatalog, heldTurn, "The refreshed catalog must be observable on the same uninterrupted provider turn")
                XCTAssertTrue(after.contains(MCPWindowToolName.agentSessionLink))
                XCTAssertTrue(after.contains(MCPWindowToolName.becomeOverseer), "Targeted bootstrap remains discoverable in the continuing flow")
                if w3Ring {
                    try await w3RegisteredRing(window: window, first: observer, second: target, firstConnection: connection, firstProvider: provider, firstPolicy: heldPolicy)
                    await cleanup()
                    return
                }
                if let w2Probe {
                    switch w2Probe {
                    case let .repeatDisplay(tools):
                        try await w2TokenTerminal(window: window, session: observer, connection: connection, runID: runID, w4BaselineTools: tools, admittedPolicy: heldPolicy)
                        let (turnID, hasQuietCertificate) = try await AgentSessionActor.run {
                            (
                                try XCTUnwrap(observer.transcript.turns.last?.id),
                                observer.items.contains { $0.quietCheckInWakeID != nil }
                            )
                        }
                        XCTAssertTrue(hasQuietCertificate, "W1 must already hold a real terminal certificate")
                        try await w2TokenTerminal(window: window, session: observer, connection: connection, runID: runID, delayed: true, w4Display: true, w4Repeat: true, admittedPolicy: heldPolicy)
                        let secondTurnID = await AgentSessionActor.run { observer.transcript.turns.last?.id }
                        XCTAssertEqual(secondTurnID, turnID, "W2 continues the same canonical turn")
                    case .lateMarker:
                        try await w3InactiveBaseline(window: window, session: observer, connection: connection, provider: provider, stale: false, lateMarker: true)
                    case let .inactiveBaseline(stale):
                        try await w3InactiveBaseline(window: window, session: observer, connection: connection, provider: provider, stale: stale)
                    case let .terminal(reply, tool, delayed, tracked, cancel, corrupt):
                        try await w2TokenTerminal(window: window, session: observer, connection: connection, runID: runID, reply: reply, tool: tool, delayed: delayed, tracked: tracked, cancel: cancel, corrupt: corrupt, w4Display: w4Display, admittedPolicy: heldPolicy)
                    case .lateAttention:
                        try await w2LateAttention(window: window, session: observer, target: target, endpoint: endpoint)
                    case .periodicQuiet:
                        let endedCatalogAttempt = await AgentSessionActor.run {
                            observer.endRunAttempt(ifCurrent: catalogAttempt, source: "periodic quiet catalog setup settled")
                        }
                        XCTAssertTrue(endedCatalogAttempt)
                        try await exercisePeriodicQuietHandoff(
                            window: window, session: observer, endpoint: endpoint, connection: connection,
                            runID: runID, admittedPolicy: XCTUnwrap(heldPolicy)
                        )
                    }
                    await cleanup()
                    return
                }
                let afterDefinitions = try await provider.definitions(wireCaptureName: inbound ? "inbound-after" : (activate ? "activation-after" : "grant-after"))
                try DiscoveryArtifactCapture.write(afterDefinitions, name: inbound ? "inbound-after" : (activate ? "activation-after" : "grant-after"))
                let full = try XCTUnwrap(afterDefinitions.first { $0["name"] as? String == MCPWindowToolName.agentSessionLink })
                XCTAssertGreaterThan(DiscoveryArtifactCapture.operations(full).count, 4)
                if activate {
                    let noLinks = await authority.links(forObserver: observerID)
                    XCTAssertTrue(noLinks.items.isEmpty)
                    let stable = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(stable?.expectedSurface, stable?.returnedSurface)
                    XCTAssertEqual(stable?.hasAnyActiveLink, false)
                    XCTAssertEqual(stable?.isReady, false, "Activation is never prompt authority")
                    let frameCount = frames.snapshot.count
                    await manager.notifyToolListChangedForAgentSession(observerID)
                    _ = try await provider.listTools()
                    XCTAssertEqual(frames.snapshot.count, frameCount, "Stable full/no-link must not loop notices")

                    // Disabling MCP leaves activation and link membership unchanged. A full list
                    // shaped before disable must fail without publishing over the disabled projection.
                    let fullProjection = try XCTUnwrap(stable)
                    let fullSurface = try XCTUnwrap(fullProjection.expectedSurface)
                    let emptySurface = Data("[]".utf8)
                    let paused = expectation(description: "tools/list sampled activated full before global MCP disable")
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting {
                        paused.fulfill()
                        await disabledCatalogGate.hold()
                    }
                    delayedCatalog = Task { try await connection.client.request(method: "tools/list", params: [:], timeoutSeconds: 2) }
                    await fulfillment(of: [paused], timeout: 2)
                    await manager.debugSetAfterExpectedCatalogSurfaceForTesting(nil)
                    catalogDisabledForTesting = true
                    await manager.setEnabled(false)
                    await manager.notifyToolListChangedForAgentSession(observerID)
                    let disabledObservation = await manager.debugRunCatalogProjection(for: runID)
                    let disabledProjection = try XCTUnwrap(disabledObservation)
                    XCTAssertGreaterThan(disabledProjection.projectionRevision, fullProjection.projectionRevision)
                    XCTAssertEqual(disabledProjection.expectedSurface, emptySurface)
                    XCTAssertEqual(disabledProjection.returnedSurface, fullSurface)
                    XCTAssertEqual(disabledProjection.hasAnyActiveLink, fullProjection.hasAnyActiveLink)
                    XCTAssertEqual(disabledProjection.hasActiveOutboundLink, fullProjection.hasActiveOutboundLink)
                    let hasActivationWhileDisabled = await AgentSessionActor.run { observer.oversight.overseerActivation != nil }
                    XCTAssertTrue(hasActivationWhileDisabled)
                    XCTAssertTrue(AgentSessionLinkCodexCatalogRepair.isStuckProjection(disabledProjection))
                    XCTAssertFalse(AgentSessionLinkCodexCatalogRepair.projectionResolvesCycle(disabledProjection))

                    XCTAssertEqual(disabledProjection.routeToken, route)
                    XCTAssertFalse(disabledProjection.isReady, "Activation still grants no prompt authority")
                    await disabledCatalogGate.release()
                    let rejected = try await XCTUnwrap(delayedCatalog).value
                    try assertCatalogRetry(rejected)
                    let afterRejection = await manager.debugRunCatalogProjection(for: runID)
                    XCTAssertEqual(afterRejection, disabledObservation, "A rejected list must preserve the exact disabled projection")

                    let emptyList = try await provider.listTools()
                    XCTAssertFalse(emptyList.contains(MCPWindowToolName.agentSessionLink))
                    XCTAssertFalse(emptyList.contains(MCPWindowToolName.becomeOverseer))
                    let freshObservation = await manager.debugRunCatalogProjection(for: runID)
                    let freshProjection = try XCTUnwrap(freshObservation)
                    XCTAssertEqual(freshProjection.expectedSurface, emptySurface)
                    XCTAssertEqual(freshProjection.returnedSurface, emptySurface)
                    XCTAssertEqual(freshProjection.hasAnyActiveLink, fullProjection.hasAnyActiveLink)
                    XCTAssertEqual(freshProjection.hasActiveOutboundLink, fullProjection.hasActiveOutboundLink)
                    XCTAssertFalse(freshProjection.isReady)
                    XCTAssertFalse(AgentSessionLinkCodexCatalogRepair.isStuckProjection(freshProjection))
                    XCTAssertTrue(AgentSessionLinkCodexCatalogRepair.projectionResolvesCycle(freshProjection))
                    let hasActivationAfterEmpty = await AgentSessionActor.run { observer.oversight.overseerActivation != nil }
                    XCTAssertTrue(hasActivationAfterEmpty)

                    await manager.setEnabled(true)
                    catalogDisabledForTesting = false
                    await manager.notifyToolListChangedForAgentSession(observerID)
                    let restored = try await provider.listTools()
                    XCTAssertTrue(restored.contains(MCPWindowToolName.agentSessionLink))
                    XCTAssertTrue(restored.contains(MCPWindowToolName.becomeOverseer), "Re-enabling oversight restores bootstrap too")
                }
                let response = try await provider.listLinks()
                let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                let result = try XCTUnwrap(object["result"] as? [String: Any])
                // An activated Overseer with no links lists an empty inventory instead of an error.
                XCTAssertNotEqual(result["isError"] as? Bool, true, response.rawJSON)
                let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                let text = content.compactMap { $0["text"] as? String }.joined()
                if activate {
                    let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                    XCTAssertEqual((payload["items"] as? [[String: Any]])?.count, 0)
                }
                if !activate {
                    let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                    let listed = try XCTUnwrap(payload["items"] as? [[String: Any]])
                    XCTAssertEqual(listed.count, 1)
                    XCTAssertEqual(listed.first?["session_id"] as? String, expectedTargetID.uuidString)
                    XCTAssertEqual(listed.first?["link_id"] as? String, item?.linkID.uuidString)
                    XCTAssertEqual(listed.first?["managed"] as? Bool, true)
                }
                if activate {
                    window.apiSettingsViewModel.isClaudeCodeConnected = true
                    try await AsyncTestWait.waitUntil("activated fixture destination availability") { window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable }
                    AgentModelCatalogRuntime.shared.record([AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
                    defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                    let created = try await connection.callTool(name: MCPWindowToolName.agentSessionLink, arguments: ["op": "create_lane", "model_id": "claudeCode:sonnet:high", "idempotency_key": "activated-discovery-first-lane", "_rawJSON": true], timeoutSeconds: 10)
                    let object = try MCPExportWatchdogIntegrationTests.responseObject(from: created)
                    let result = try XCTUnwrap(object["result"] as? [String: Any])
                    XCTAssertNotEqual(result["isError"] as? Bool, true, created.rawJSON)
                    let createdContent = try XCTUnwrap(result["content"] as? [[String: Any]])
                    let createdText = createdContent.compactMap { $0["text"] as? String }.joined()
                    let createdReceipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(createdText.utf8)) as? [String: Any])
                    XCTAssertEqual(createdReceipt["result"] as? String, "created", created.rawJSON)
                    XCTAssertEqual(createdReceipt["linked"] as? Bool, true, created.rawJSON)
                    let inventory = await authority.links(forObserver: observerID)
                    XCTAssertEqual(inventory.items.count, 1)
                    let link = try XCTUnwrap(inventory.items.first)
                    grant = .init(linkID: link.linkID, generation: link.generation)
                }
                let routeAfter = await manager.authoritativeRunCatalogRouteToken(runID: runID, windowID: runRouteID, tabID: observerTab)
                XCTAssertEqual(routeAfter, route)
                let finalObserverState = await AgentSessionActor.run {
                    (
                        sameClaudeController: observer.claudeController === provider,
                        runID: observer.runID,
                        runState: observer.runState,
                        parentSessionID: observer.parentSessionID,
                        isMCPOriginated: observer.isMCPOriginated,
                        hasMCPControlContext: observer.mcpControlContext != nil
                    )
                }
                XCTAssertTrue(finalObserverState.sameClaudeController)
                XCTAssertEqual(finalObserverState.runID, runID)
                XCTAssertEqual(finalObserverState.runState, .running)
                let finalTurn = await provider.heldTurnSnapshot
                XCTAssertEqual(finalTurn, heldTurn, "No completion, interruption, restart, or controller replacement during discovery")
                XCTAssertNil(finalObserverState.parentSessionID)
                XCTAssertFalse(finalObserverState.isMCPOriginated)
                XCTAssertFalse(finalObserverState.hasMCPControlContext)
                XCTAssertFalse(vm.isMCPControlled(tabID: observerTab))
                print("LIVE_OVERSEE_DISCOVERY scenario_to_visible=\(visibleElapsed) catalog_watchdog=2s notification_watchdog=2s held_turn_unchanged=\(finalTurn == heldTurn) connection=\(connection.connectionID) turn=\(turnID) notification=\(frames.snapshot)")
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }

    enum DiscoveryArtifactCapture {
        static func operations(_ tool: [String: Any]) -> [String] {
            let schema = tool["inputSchema"] as? [String: Any]
            let properties = schema?["properties"] as? [String: Any]
            return (properties?["op"] as? [String: Any])?["enum"] as? [String] ?? []
        }

        static func write(_ tools: [[String: Any]], name: String) throws {
            guard let directory = DiscoveryArtifactConfiguration.directory else { return }
            let root = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let family = tools.filter { [MCPWindowToolName.agentSessionLink, MCPWindowToolName.becomeOverseer].contains($0["name"] as? String ?? "") }
            let data = try JSONSerialization.data(withJSONObject: family, options: [.sortedKeys, .withoutEscapingSlashes])
            try data.write(to: root.appendingPathComponent(name + ".json"))
        }
    }

    private actor DiscoveryCatalogGate {
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?
        var isHeld: Bool {
            continuation != nil && !released
        }

        func hold(onHeld: (@Sendable () -> Void)? = nil) async {
            guard !released else { return }
            await withCheckedContinuation {
                continuation = $0
                onHeld?()
            }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private enum DiscoveryFailure: Error {
        case overseeRefused
    }

    private final class DiscoveryNotificationFrames: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [String] = []
        var snapshot: [String] {
            lock.withLock { frames }
        }

        func captureListChanged(_ data: Data) -> Bool {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["method"] as? String == "notifications/tools/list_changed", object["id"] == nil
            else { return false }
            return lock.withLock {
                frames.append(String(decoding: data, as: UTF8.self))
                return frames.count == 1
            }
        }
    }

    /// A controllable provider with a held turn and its own real Agent MCP client; never launches a CLI.
    actor HeldDiscoveryProvider: NativeAgentRuntimeControlling, MCPRunRoutingCleanupRetaining {
        struct HeldTurnSnapshot: Equatable {
            let activeTurnID: UUID?
            let lifecycleRevision: Int
        }

        private var connection: PersistentMCPTestEndpoint?
        private var routingReceipts: [MCPRunRoutingCleanupReceipt] = []
        private(set) var activeTurnID: UUID?
        private var lifecycleRevision = 0
        var heldTurnSnapshot: HeldTurnSnapshot {
            .init(activeTurnID: activeTurnID, lifecycleRevision: lifecycleRevision)
        }

        private var configuration = SessionLinkNativeConfigurationFixture()
        private let eventPair = AsyncStream<NativeAgentRuntimeEvent>.makeStream()
        var hasActiveSession: Bool {
            connection != nil
        }

        var hasTurnInFlight: Bool {
            activeTurnID != nil
        }

        var events: AsyncStream<NativeAgentRuntimeEvent> {
            eventPair.stream
        }

        func attach(_ connection: PersistentMCPTestEndpoint) {
            self.connection = connection
        }

        func currentConnection() throws -> PersistentMCPTestEndpoint {
            try XCTUnwrap(connection)
        }

        func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
            guard connection != nil, receipt.routeOwner != nil, !receipt.isConsumed,
                  receipt.managerIdentity == ObjectIdentifier(ServerNetworkManager.shared) else { return false }
            if let initial = routingReceipts.first {
                guard initial.routeOwner === receipt.routeOwner, initial.runID == receipt.runID,
                      initial.routeID == receipt.routeID else { return false }
            }
            if !routingReceipts.contains(receipt) { routingReceipts.append(receipt) }
            return true
        }

        var currentRoutingReceipt: MCPRunRoutingCleanupReceipt? {
            routingReceipts.last.flatMap { $0.isConsumed ? nil : $0 }
        }

        func ensureEventsStreamReady() {}
        func resetEventsStreamForNewRun() {
            lifecycleRevision += 1
        }

        func startOrResume(existingSessionID _: String?, model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?, systemPromptOverride _: String?) async throws -> NativeAgentRuntimeSessionRef {
            lifecycleRevision += 1
            return currentSessionRef()
        }

        func currentSessionRef() -> NativeAgentRuntimeSessionRef {
            .init(sessionID: "held-discovery-provider")
        }

        func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
            _ = configuration.apply()
        }

        func applyModelAndEffortWithProof(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> NativeAgentRuntimeConfigurationApplication {
            configuration.apply()
        }

        func sendUserMessage(_: String, configuration proof: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
            try configuration.validate(proof)
            return try await sendUserMessage("")
        }

        private var sendSuspension: (@Sendable () async -> Void)?

        func setSendSuspension(_ suspension: @escaping @Sendable () async -> Void) {
            sendSuspension = suspension
        }

        func sendUserMessage(_: String) async throws -> UUID {
            let id = UUID()
            lifecycleRevision += 1
            activeTurnID = id
            let suspension = sendSuspension
            sendSuspension = nil
            await suspension?()
            return id
        }

        func completeActiveTurn() {
            guard let id = activeTurnID else { return }
            activeTurnID = nil
            lifecycleRevision += 1
            eventPair.continuation.yield(.turnCompleted(turnID: id, status: .completed))
        }

        func listTools() async throws -> Set<String> {
            try await Set(definitions().compactMap { $0["name"] as? String })
        }

        func definitions(wireCaptureName: String? = nil) async throws -> [[String: Any]] {
            let connection = try XCTUnwrap(connection)
            let response = try await connection.client.request(method: "tools/list", params: [:], timeoutSeconds: 2)
            if let name = wireCaptureName, let directory = DiscoveryArtifactConfiguration.directory {
                let root = URL(fileURLWithPath: directory, isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try Data(response.rawJSON.utf8).write(to: root.appendingPathComponent(name + "-wire.json"))
            }
            let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
            let result = try XCTUnwrap(object["result"] as? [String: Any])
            return try XCTUnwrap(result["tools"] as? [[String: Any]])
        }

        func listLinks() async throws -> PersistentMCPTestRPCResponse {
            try await XCTUnwrap(connection).callTool(name: MCPWindowToolName.agentSessionLink, arguments: ["op": "list", "_rawJSON": true], timeoutSeconds: 2)
        }

        func interruptTurn(reason _: String) -> NativeAgentRuntimeInterruptOutcome {
            lifecycleRevision += 1
            return .noTurnInFlight
        }

        func shutdown() async {
            lifecycleRevision += 1
            activeTurnID = nil
            let previous = connection
            let receipts = routingReceipts
            connection = nil
            routingReceipts.removeAll()
            eventPair.continuation.finish()
            previous?.client.close()
            await previous?.connectionManager.stop()
            if let previous { await ServerNetworkManager.shared.debugRemoveConnection(previous.connectionID) }
            for receipt in receipts {
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt)
            }
        }

        func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) {}
    }
#endif
#if DEBUG
    private final class W4TranscriptObservationBox: Sendable {
        private struct State {
            var isCandidateActive: Bool
            var stagedSnapshots: [AgentTranscriptUISnapshot] = []
            var repeatPublications = 0
        }

        private let state: OSAllocatedUnfairLock<State>

        init(isCandidateActive: Bool) {
            state = OSAllocatedUnfairLock(initialState: State(isCandidateActive: isCandidateActive))
        }

        func setCandidateActive(_ active: Bool) {
            state.withLock { $0.isCandidateActive = active }
        }

        func recordSnapshotIfStaged(_ snapshot: AgentTranscriptUISnapshot) {
            state.withLock { state in
                guard state.isCandidateActive else { return }
                state.stagedSnapshots.append(snapshot)
            }
        }

        func drainStagedSnapshots() -> [AgentTranscriptUISnapshot] {
            state.withLock { state in
                let snapshots = state.stagedSnapshots
                state.stagedSnapshots.removeAll(keepingCapacity: true)
                return snapshots
            }
        }

        func incrementRepeatPublications() -> Int {
            state.withLock { state in
                state.repeatPublications += 1
                return state.repeatPublications
            }
        }

        var repeatPublications: Int {
            state.withLock { $0.repeatPublications }
        }
    }

    @AgentSessionActor
    private extension AgentSessionLinkLiveDiscoveryTests {
        private func w3InactiveBaseline(window: WindowState, session: AgentTabSession, connection: PersistentMCPTestEndpoint, provider: HeldDiscoveryProvider, stale: Bool, lateMarker: Bool = false) async throws {
            let (connected, vm) = await MainActor.run {
                let connected = window.apiSettingsViewModel.isClaudeCodeConnected
                window.apiSettingsViewModel.isClaudeCodeConnected = true
                return (connected, window.agentModeViewModel)
            }
            let restoreConnected: () async -> Void = {
                await MainActor.run {
                    window.apiSettingsViewModel.isClaudeCodeConnected = connected
                }
            }
            do {
                let endpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: session.tabID)
                let setupAttempt = try XCTUnwrap(session.activeRunOwnership)
                guard session.endRunAttempt(ifCurrent: setupAttempt, source: "inactive after held catalog setup") else {
                    XCTFail("Only the exact setup attempt may yield the idle fixture")
                    throw CancellationError()
                }
                session.appendItem(.user("ordinary baseline", sequenceIndex: session.nextSequenceIndex))
                session.appendItem(.assistant("ordinary conclusion", sequenceIndex: session.nextSequenceIndex))
                session.runState = .completed
                vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
                let original = try XCTUnwrap(session.transcript.turns.last)
                let activeSiblingID = try await MainActor.run {
                    let activeSibling = try XCTUnwrap(window.workspaceManager.activeWorkspace?.composeTabs.first { $0.id != session.tabID })
                    vm.test_setCurrentTabIDOverride(activeSibling.id)
                    XCTAssertNotEqual(vm.currentTabID, session.tabID)
                    return activeSibling.id
                }
                session.oversight.autoWakeOnUpdates = true
                session.isPreparingInitialWorktree = true
                let target = await vm.session(for: activeSiblingID)
                target.installRunID(UUID())
                _ = target.beginRunAttempt(source: "W3 ordinary reservation cause")
                target.runState = .running
                target.appendItem(.assistant("ordinary reservation cause", sequenceIndex: target.nextSequenceIndex))
                let runService = await vm.test_initializeRunService()
                await runService.test_publishNaturalCompletion(target)
                XCTAssertEqual(target.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1))
                let bridge = AgentSessionLinkRuntimeBridge.shared
                await bridge.test_settleTargetPublications()
                await bridge.test_refreshStatus(sessionIDs: [endpoint.sessionID])
                let reserved = try XCTUnwrap(session.oversight.pendingAutoWake)
                reserved.task?.cancel()
                await reserved.task?.value
                XCTAssertNotNil(reserved.wakeFingerprint)
                let wake = reserved.wakeID
                session.isPreparingInitialWorktree = false
                let claim = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkPromptClaim(for: session, dispatchID: .autoWake(wakeID: wake)))
                XCTAssertTrue(claim.routineQuietCheckIn)
                XCTAssertNotNil(vm.test_linkExecution.agentSessionLinkPrepareAutoWakeDispatch(wakeID: wake, endpoint: endpoint))
                let binding = vm.test_runtimeHost.providerBindingService
                let preferences = binding.preferences
                let runtime = ClaudeControllerLaunchPolicy.resolve(
                    permissionMode: binding.runtimePermission(for: session.selectedAgent, profile: session.permissionProfile).claudePermissionMode,
                    profile: session.permissionProfile, defaults: preferences.defaults, securePermissions: preferences.securePermissions
                )
                let permission = ClaudeAgentToolPreferences.resolvePermissionMode(
                    requestedMode: runtime.permissionMode ?? session.permissionProfile.claudePermissionMode,
                    agentKind: session.selectedAgent, selectedModelRaw: session.selectedModelRaw,
                    unsupportedAutoFallback: session.parentSessionID == nil ? .autoApproveEdits : .fullAccess
                )
                let workspacePath = try await MainActor.run { try vm.effectiveWorkspacePath(for: session) }
                vm.test_runtimeHost.claudeCoordinator.test_setControllerLaunchSettings(.init(
                    runtimeVariant: session.selectedAgent.claudeRuntimeVariant ?? .standard,
                    workspacePath: workspacePath,
                    permissionMode: permission.effectiveMode, allowNativeBashTool: runtime.allowNativeBashTool,
                    mcpStrictMode: runtime.mcpStrictMode
                ), for: session)
                // This test keeps the existing native pipe. Do not substitute a run service whose
                // policy/PID callbacks would skip the real originating host's startup admission.
                let acceptedReturn = TestReleaseFence(name: "W3 actual native call before fake acceptance")
                defer { acceptedReturn.release() }
                await provider.setSendSuspension { await acceptedReturn.enterAndWait() }
                let before = await provider.heldTurnSnapshot
                let recorder = AgentRunStartOutcomeRecorder()
                // Sibling completion and its saves can refresh this transcript during setup.
                // Establish the requested currency at the dispatch boundary we measure.
                if stale { session.derivedTranscriptSyncState = nil }
                var rebuilds = 0
                AgentTranscriptDebugInstrumentation.configure(.init(rebuildHandler: { _ in rebuilds += 1 }))
                defer { AgentTranscriptDebugInstrumentation.reset() }
                await vm.startAgentRun(tabID: session.tabID, initialMessage: "", directStartOptions: .laneUpdate(wakeID: wake), startOutcome: recorder)
                XCTAssertEqual(recorder.outcome, .accepted)
                guard await acceptedReturn.waitUntilEntered() else {
                    let history = await ServerNetworkManager.shared.debugRunRoutingHistoryPayload(runID: session.runID, limit: 30)
                    print("W3_FULL_START_CALL_REFUSED routing=\(history)")
                    throw CancellationError()
                }
                let dispatchOwner = try XCTUnwrap(session.activeRunOwnership)
                XCTAssertNotNil(session.quietLedger.baseline(owner: dispatchOwner))
                XCTAssertEqual(rebuilds, stale ? 1 : 0, "Only an old transcript is rebuilt, before the attempt takes its baseline")
                if lateMarker {
                    AgentTranscriptDebugInstrumentation.reset()
                    let actualTask = session.agentTask
                    weak let producer = session.oversight.pendingAutoWake?.quietMarkerProducerLifetime
                    XCTAssertNotNil(producer)
                    XCTAssertFalse(session.liveItemIDs.contains(wake))
                    let openingFacts = try XCTUnwrap(session.quietLedger.facts)
                    XCTAssertEqual(openingFacts.ordinaryThrough, openingFacts.settledThrough, "The existing ordinary baseline precedes W1")
                    try await w2TokenTerminal(window: window, session: session, connection: connection, runID: XCTUnwrap(session.runID), w3Owner: dispatchOwner)
                    XCTAssertTrue(session.quietLedger.hiddenSourceIDs.contains(wake))
                    let successor = session.beginRunAttempt(source: "W3 later W2 owner")
                    let successorWake = UUID()
                    session.quietLedger.markRoutineWake(owner: successor, wakeID: successorWake)
                    session.runState = .running
                    let foreign = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: session.nextSequenceIndex)
                    XCTAssertTrue(session.appendAcceptedHostMarker(foreign))
                    XCTAssertNil(session.items.last?.quietCheckInWakeID)
                    acceptedReturn.release()
                    try await AsyncTestWait.waitUntil("late real native acceptance materializes W1 during W2") {
                        await AgentSessionActor.run { session.liveItemIDs.contains(wake) }
                    }
                    XCTAssertEqual(session.items.first { $0.id == wake }?.quietCheckInWakeID, wake)
                    XCTAssertNil(session.items.first { $0.id == foreign.id }?.quietCheckInWakeID)
                    XCTAssertEqual(session.activeRunOwnership, successor)
                    XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: openingFacts.settledThrough + 1, ordinaryThrough: openingFacts.ordinaryThrough))
                    await provider.completeActiveTurn()
                    await actualTask?.value
                    try await AsyncTestWait.waitUntil("old native producer cohort retires") {
                        await AgentSessionActor.run { producer == nil }
                    }
                    XCTAssertTrue(session.quietLedger.hiddenSourceIDs.contains(wake), "Materialized ownership survives final producer release")
                    XCTAssertEqual(session.activeRunOwnership, successor)
                    let currentReceipt = await provider.currentRoutingReceipt
                    try renewFixtureAttempt(successor, session: session, host: vm.test_runtimeHost, connectionID: connection.connectionID, policy: XCTUnwrap(currentReceipt))
                    try await w2TokenTerminal(window: window, session: session, connection: connection, runID: XCTUnwrap(session.runID), w3Owner: successor, expectOrdinary: true)
                    // Rows that are not W2's own make W2 ordinary. They never change W1's verdict.
                    XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: openingFacts.settledThrough + 2, ordinaryThrough: openingFacts.settledThrough + 2))
                    XCTAssertEqual(session.items.first { $0.id == wake }?.quietCheckInWakeID, wake, "W2 cannot adopt W1's late member")
                    XCTAssertNil(session.items.first { $0.id == foreign.id }?.quietCheckInWakeID)
                    XCTAssertFalse(session.items.contains { $0.quietCheckInWakeID == successorWake })
                    let markerIndex = try XCTUnwrap(session.items.firstIndex { $0.id == wake })
                    _ = session.removeItem(at: markerIndex)
                    session.clearDerivedTranscriptCaches()
                    XCTAssertFalse(session.quietLedger.hiddenSourceIDs.contains(wake), "Exact source and anchor retirement remove only that proof")
                    let reboundBinding = await vm.test_installPersistentSessionBinding(sessionID: UUID(), on: session, updateWorkspaceMetadata: true)
                    _ = try XCTUnwrap(reboundBinding)
                    let revision = session.sourceItemsRevision
                    let rows = session.items
                    let acceptedAt = Date()
                    vm.test_linkExecution.agentSessionLinkRecordAcceptedAutoWake(claim, acceptedAt: acceptedAt)
                    XCTAssertEqual(session.items, rows, "An old binding's captured acceptance cannot append a marker")
                    XCTAssertEqual(session.sourceItemsRevision, revision)
                    print("W3_LATE_MARKER own=certified foreign=ordinary retired=true staleBinding=rejected")
                    await restoreConnected()
                    return
                }
                acceptedReturn.release()
                do {
                    try await AsyncTestWait.waitUntil("full startAgentRun physically accepts native fake input") {
                        let advanced = await provider.heldTurnSnapshot.lifecycleRevision > before.lifecycleRevision
                        let materialized = await AgentSessionActor.run { session.liveItemIDs.contains(wake) }
                        return advanced && materialized
                    }
                } catch {
                    let history = await ServerNetworkManager.shared.debugRunRoutingHistoryPayload(runID: session.runID, limit: 30)
                    let data = try JSONSerialization.data(withJSONObject: history, options: [.sortedKeys])
                    print("W3_FULL_START_REFUSAL state=\(session.runState) owner=\(String(describing: session.activeRunOwnership)) phase=\(String(describing: session.oversight.pendingAutoWake?.phase)) routing=\(String(decoding: data, as: UTF8.self))")
                    throw error
                }
                let owner = try XCTUnwrap(session.activeRunOwnership)
                XCTAssertEqual(session.quietLedger.routineWakeID(owner: owner), wake)
                let baseline = session.quietLedger.baseline(owner: owner)
                XCTAssertNotNil(baseline)
                XCTAssertEqual(baseline?.turnID, original.id)
                XCTAssertEqual(baseline?.local.conclusionActivityID, original.conclusionActivityID)
                XCTAssertEqual(baseline?.local.completedAt, original.completedAt)
                AgentTranscriptDebugInstrumentation.reset()
                print("W3_FULL_START stale=\(stale) owner=\(owner.attemptID) wake=\(wake) baseline=\(baseline != nil) rebuilds=\(rebuilds)")
                try await w2TokenTerminal(window: window, session: session, connection: connection, runID: XCTUnwrap(session.runID), w3Owner: owner, w3Provider: provider)
                await restoreConnected()
            } catch {
                await restoreConnected()
                throw error
            }
        }

        /// A reply through normal native ingress, optional real host tool requests, and the production
        /// terminal. The only eligibility input this fixture supplies is the routine wake's origin.
        func w2TokenTerminal(
            window: WindowState, session: AgentTabSession, connection: PersistentMCPTestEndpoint, runID: UUID,
            reply: String? = AgentQuietCheckInMode.token, tool: String? = nil, delayed: Bool = false,
            tracked: Bool = true, cancel: Bool = false, corrupt: Bool = false,
            w3Owner: AgentRunOwnership? = nil, expectOrdinary: Bool = false, w3Provider: HeldDiscoveryProvider? = nil,
            w4Display: Bool = false, w4Repeat: Bool = false, w4BaselineTools: Int = 0,
            admittedPolicy: MCPRunRoutingCleanupReceipt? = nil, fixtureInitialOwner: AgentRunOwnership? = nil
        ) async throws {
            let quiet = reply == AgentQuietCheckInMode.token && tool == nil && tracked && !cancel && !corrupt && !expectOrdinary
            let vm = await MainActor.run { window.agentModeViewModel }
            let deliveryHost = vm.test_runtimeHost
            XCTAssertTrue(deliveryHost.scope.sessions[session.tabID] === session)
            let connection = try await w3Provider?.currentConnection() ?? connection
            let claude = session.selectedAgent == .claudeCode
            _ = await vm.test_initializeRunService()
            if admittedPolicy != nil, w3Owner == nil, fixtureInitialOwner == nil, let setupAttempt = session.activeRunOwnership {
                // The catalog probe only establishes the socket. Do not let replacing that
                // synthetic setup account for an extra ordinary terminal in this control.
                guard session.endRunAttempt(ifCurrent: setupAttempt, source: "fixture catalog setup settled") else {
                    XCTFail("Only the exact setup attempt may yield the terminal fixture")
                    throw CancellationError()
                }
            }
            let openingFacts = try XCTUnwrap(session.quietLedger.facts)
            if w3Owner == nil, !w4Repeat {
                session.appendItem(.user("routine fixture origin", sequenceIndex: session.nextSequenceIndex))
                for _ in 0 ..< w4BaselineTools {
                    let invocation = UUID()
                    // Native ingress completes one canonical row in place. A separate raw
                    // call row would remain pending and the real terminal finalizer would
                    // rewrite it during W1, correctly invalidating that synthetic range.
                    session.appendItem(.toolResult(name: "read_file", invocationID: invocation, argsJSON: #"{"path":"example.swift"}"#, resultJSON: #"{"content":"ordinary"}"#, isError: false, sequenceIndex: session.nextSequenceIndex))
                }
                session.appendItem(.assistant("ordinary baseline conclusion", sequenceIndex: session.nextSequenceIndex))
                if w4BaselineTools > 0 {
                    session.runState = .running
                    vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
                }
                session.runState = .completed
                vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
                if w4BaselineTools > 0 {
                    XCTAssertEqual(Set(session.items.filter { $0.toolName == "read_file" }.compactMap(\.toolInvocationID)).count, w4BaselineTools)
                    XCTAssertFalse(session.items.contains { $0.kind == .toolCall }, "Completed ordinary baseline has no unfinished native tool row")
                }
            }
            func publishPresentationToUI() async {
                let (revision, restorationStore) = await MainActor.run {
                    (vm.activeTranscriptPresentation.revision, vm.transcriptRestoration)
                }
                let snapshot = await deliveryHost.w25RefreshDerivedTranscriptState(
                    session: session,
                    reason: .manualRefresh,
                    revision: revision,
                    restorationStore: restorationStore
                )
                await MainActor.run {
                    vm.ui.statusPills.cacheBindingsSnapshot(snapshot)
                    _ = vm.publishTranscriptPresentation(from: snapshot, forceRevision: false)
                    vm.syncTranscriptUIState()
                }
            }
            if w4Repeat {
                await publishPresentationToUI()
            }
            let observationBox = W4TranscriptObservationBox(isCandidateActive: session.quietDisplayCandidate != nil)
            let originalMaskChanged = session.onQuietDisplayMaskChanged
            session.onQuietDisplayMaskChanged = { updated in
                observationBox.setCandidateActive(updated.quietDisplayCandidate != nil)
                originalMaskChanged?(updated)
            }
            let repeatSubscription: AnyCancellable? = await MainActor.run {
                let repeatBaseline = vm.ui.transcript.snapshot
                // Compare whole value trees, not just leaf membership: Equatable includes
                // summary-only groups, nested sections, counts, narration and tool state.
                return w4Repeat ? vm.ui.transcript.$snapshot.sink { snapshot in
                    let count = observationBox.incrementRepeatPublications()
                    XCTAssertEqual(snapshot.presentation.visibleRows, repeatBaseline.presentation.visibleRows, "Repeat W2 publication \(count): exact rows")
                    XCTAssertEqual(snapshot.presentation.visibleBlocks, repeatBaseline.presentation.visibleBlocks, "Repeat W2 publication \(count): complete blocks/summaries")
                    XCTAssertEqual(snapshot.archivedBlocks, repeatBaseline.archivedBlocks, "Repeat W2 publication \(count): archived blocks/summaries")
                } : nil
            }
            let owner = w3Owner ?? fixtureInitialOwner ?? session.beginRunAttempt(source: "W2.token-terminal")
            if let admittedPolicy {
                try renewFixtureAttempt(owner, session: session, host: deliveryHost, connectionID: connection.connectionID, policy: admittedPolicy)
            }
            let attemptStart = try XCTUnwrap(session.quietLedger.startKey(owner: owner))
            let openingTerminalRevision = session.lastTerminalCommitRevision
            let preparedRevision = session.sourceItemsRevision
            session.runState = .running
            if w4BaselineTools > 0 || w4Repeat {
                XCTAssertEqual(session.sourceItemsRevision, preparedRevision, "Prepared fixture must not structurally change when the attempt becomes running")
            }
            let handler = deliveryHost.claudeCoordinator.testToolTrackingHandler(for: session)
            let codex = deliveryHost.codexCoordinator
            let decoder = CodexNativeSessionController(client: CodexAppServerClient(), runID: runID, tabID: session.tabID, windowID: deliveryHost.routeID, workspacePaths: .uniform(nil))
            let thread = "w2-exact-thread"
            let turn = "w2-exact-turn-\(owner.attemptID)"
            let mailbox = TestReleaseFence(name: "before the queued host callback")
            var translator = ClaudeSDKNDJSONTranslator(isRepoPromptToolName: { MCPIntegrationHelper.isRepoPromptToolName($0) })
            var nativeTask: Task<Void, Never>?
            var terminalTask: Task<Void, Never>?
            let terminalDelivered = AsyncStream<Void>.makeStream()
            if claude {
                await handler.startTracking(runID: runID, session: session, clientNameHint: nil)
            } else {
                session.codexController = decoder
                session.codexConversationID = thread
                session.codexPendingTurnKind = .user
                decoder.test_installThreadState(threadID: thread, authoritativeTurnID: turn, routingTurnID: turn)
                await codex.test_handleCodexNativeEvent(.turnStarted(turnID: turn), session: session, sourceController: decoder)
                await codex.testStartCodexToolTracking(for: session, runID: runID)
                let events = decoder.events
                nativeTask = Task { @AgentSessionActor in
                    for await event in events {
                        await codex.test_handleCodexNativeEvent(event, session: session, sourceController: decoder)
                        if case .turnCompleted = event { terminalDelivered.continuation.yield(()) }
                    }
                }
            }
            if w3Owner == nil {
                session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
            } else {
                XCTAssertNotNil(session.quietLedger.routineWakeID(owner: owner), "The assembled caller supplies its actual qualified owner")
            }
            observationBox.setCandidateActive(session.quietDisplayCandidate != nil)
            let ownedWake = session.quietLedger.routineWakeID(owner: owner)
            var w4Published = 0
            let w4CanonicalBefore = session.items
            let w4Subscription: AnyCancellable? = await MainActor.run {
                w4Display ? vm.ui.transcript.$snapshot.sink { snapshot in
                    observationBox.recordSnapshotIfStaged(snapshot)
                } : nil
            }
            func assertStagedW4Snapshots() {
                guard w4Display else { return }
                func allBlocks(_ blocks: [AgentTranscriptRenderBlock]) -> [AgentTranscriptRenderBlock] {
                    blocks.flatMap { [$0] + allBlocks($0.groupedHistory?.sections.flatMap(\.childBlocks) ?? []) }
                }
                for snapshot in observationBox.drainStagedSnapshots() {
                    w4Published += 1
                    let blocks = allBlocks(snapshot.presentation.visibleBlocks + snapshot.archivedBlocks)
                    let rows = snapshot.presentation.visibleRows + blocks.flatMap(\.rows)
                    XCTAssertFalse(rows.contains { $0.sequenceIndex >= attemptStart && ($0.kind != .system || $0.id == ownedWake) }, "No provisional source member in any published snapshot")
                    XCTAssertFalse(blocks.flatMap(\.activityIDs).contains { id in
                        session.items.contains { $0.id == id && $0.sequenceIndex >= attemptStart && ($0.kind != .system || $0.id == ownedWake) }
                    }, "No nested group membership or narration carrier")
                }
            }
            func w4Publish() async {
                guard w4Display else { return }
                await publishPresentationToUI()
                assertStagedW4Snapshots()
            }
            await w4Publish()
            if w4Display, !w4Repeat {
                let wake = try XCTUnwrap(ownedWake)
                XCTAssertTrue(session.appendAcceptedHostMarker(.laneUpdateAutoWake(wakeID: wake, acceptedAt: Date(), sequenceIndex: session.nextSequenceIndex)))
                await w4Publish()
                if !quiet {
                    let foreign = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: session.nextSequenceIndex)
                    XCTAssertTrue(session.appendAcceptedHostMarker(foreign))
                    await w4Publish()
                    let foreignVisible = await MainActor.run {
                        vm.ui.transcript.snapshot.presentation.visibleRows.contains { $0.id == foreign.id }
                    }
                    XCTAssertTrue(foreignVisible, "A foreign ordinary marker never joins the staged range")
                }
                await vm.test_handleStreamResult(.init(type: "reasoning", text: "Provisional private reasoning"), session: session, runID: runID, runAttemptID: owner.attemptID)
                await w4Publish()
                await MainActor.run { vm.test_setCurrentTabIDOverride(UUID()) }
                vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
                await MainActor.run { vm.test_setCurrentTabIDOverride(session.tabID) }
                await w4Publish()
            }
            let foreignMembers = session.items.filter { $0.sequenceIndex >= attemptStart && $0.kind == .system && $0.id != ownedWake }
            func flush() async {
                if claude { await handler.waitForPendingEventDeliveries() }
                else { await codex.testFlushCodexToolTracking(for: session) }
            }
            func assistantText(_ text: String) async throws {
                if claude {
                    let data = try JSONSerialization.data(withJSONObject: ["type": "assistant", "message": ["content": [["type": "text", "text": text]]]])
                    for stream in translator.parseNDJSONLine(data) {
                        await vm.test_handleStreamResult(stream, session: session, runID: runID, runAttemptID: owner.attemptID)
                    }
                } else {
                    await codex.test_handleCodexNativeEvent(.assistantDelta(text), session: session, sourceController: decoder)
                }
                await w4Publish()
            }
            func cleanup() async {
                session.onQuietDisplayMaskChanged = originalMaskChanged
                await MainActor.run {
                    w4Subscription?.cancel()
                    repeatSubscription?.cancel()
                }
                mailbox.release()
                await terminalTask?.value
                await decoder.shutdown()
                await nativeTask?.value
                terminalDelivered.continuation.finish()
                if claude {
                    await handler.stopTracking(for: session)
                } else {
                    await codex.testStopCodexToolTracking(for: session)
                }
            }
            do {
                if delayed {
                    if claude { handler.enqueueEventDeliveryBarrierForTesting { await mailbox.enterAndWait() } }
                    else { codex.testEnqueueCodexToolTrackingBarrier(for: session) { await mailbox.enterAndWait() } }
                    guard await mailbox.waitUntilEntered() else { throw CancellationError() }
                }
                if let tool {
                    let arguments = tool == MCPWindowToolName.agentSessionLink ? ["op": "list"] : [:]
                    let response = try await connection.client.request(method: "tools/call", params: ["name": tool, "arguments": arguments])
                    let object = try MCPExportWatchdogIntegrationTests.responseObject(from: response)
                    let refused = object["error"] != nil || (object["result"] as? [String: Any])?["isError"] as? Bool == true
                    XCTAssertEqual(refused, tool != MCPWindowToolName.agentSessionLink, response.rawJSON)
                }
                if !delayed { await flush() }
                if let reply { try await assistantText(reply) }
                XCTAssertEqual(
                    session.quietLedger.hasOrdinaryOccurrence(owner: owner),
                    (tool != nil && !delayed) || (reply != nil && reply != AgentQuietCheckInMode.token),
                    "Only a request still queued behind the held callback is undecided here"
                )
                if !tracked {
                    if claude { await handler.stopTracking(for: session) }
                    else { await codex.testStopCodexToolTracking(for: session) }
                }
                if corrupt {
                    session.test_beforeQuietMetadataSeal = {
                        session.test_beforeQuietMetadataSeal = nil
                        guard let index = session.items.lastIndex(where: { $0.text == reply }) else { XCTFail("Missing the reply row")
                            return
                        }
                        session.mutateItem(at: index) { $0.toolName = "read_file" }
                    }
                }
                terminalTask = Task { @AgentSessionActor in
                    if let w3Provider {
                        let actualTask = session.agentTask
                        await w3Provider.completeActiveTurn()
                        await actualTask?.value
                    } else if claude {
                        let id = UUID()
                        session.claudeExpectedTurnIDs.insert(id)
                        let stream = AsyncStream<NativeAgentRuntimeEvent> { c in
                            c.yield(.turnCompleted(turnID: id, status: .completed))
                            c.finish()
                        }
                        _ = await vm.test_consumeClaudeTerminalEvents(stream, session: session, runID: runID, owner: owner)
                    } else {
                        await decoder.test_handleNotification(method: "turn/completed", params: ["threadId": .string(thread), "turn": .object(["id": .string(turn), "status": .string("completed")])])
                        for await _ in terminalDelivered.stream {
                            break
                        }
                    }
                }
                if delayed {
                    let decided = session.quietLedger.hasOrdinaryOccurrence(owner: owner)
                    try await AsyncTestWait.waitUntil("terminal waits for the queued host callback, or is already ordinary") {
                        await AgentSessionActor.run {
                            (claude ? handler.pendingEventDeliveryWaiterCountForTesting : codex.testCodexToolTrackingWaiterCount(for: session)) > 0 || session.lastTerminalCommitRevision != openingTerminalRevision
                        }
                    }
                    if !decided {
                        XCTAssertEqual(session.lastTerminalCommitRevision, openingTerminalRevision, "Must drain the queue before deciding eligibility")
                    }
                    if cancel {
                        await vm.cancelAgentRun(tabID: session.tabID, completion: .terminalPublished)
                    }
                    mailbox.release()
                }
                await terminalTask?.value
                assertStagedW4Snapshots()
                XCTAssertEqual(
                    session.quietLedger.facts,
                    .init(settledThrough: openingFacts.settledThrough + 1, ordinaryThrough: quiet ? openingFacts.ordinaryThrough : openingFacts.settledThrough + 1),
                    "\(session.selectedAgent) reply=\(reply ?? "nil") tool=\(tool ?? "nil") delayed=\(delayed) tracked=\(tracked) cancel=\(cancel)"
                )
                XCTAssertNotNil(session.lastTerminalCommitRevision)
                if w4Display {
                    await w4Publish()
                    XCTAssertGreaterThan(w4Published, 0)
                    if w4Repeat {
                        XCTAssertGreaterThan(observationBox.repeatPublications, 1)
                        XCTAssertEqual(session.transcript.turns.last?.retentionTier, .full)
                        XCTAssertNil(session.quietDisplayCandidate, "W2 must finish through durable certification, not a still-held candidate")
                    }
                    XCTAssertEqual(Array(session.items.prefix(w4CanonicalBefore.count)), w4CanonicalBefore, "Local staging cannot rewrite ordinary source")
                    let expected = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
                        from: session.transcript, sourceItems: session.items, selectedAgent: session.selectedAgent,
                        previousPerformanceSnapshot: .empty
                    )
                    let (visibleRows, visibleBlocks) = await MainActor.run {
                        (vm.ui.transcript.snapshot.presentation.visibleRows, vm.ui.transcript.snapshot.presentation.visibleBlocks)
                    }
                    XCTAssertEqual(visibleRows, expected.projection.workingRows, "Terminal releases actual ordinary work, or uses durable certified omission")
                    XCTAssertEqual(visibleBlocks, expected.projection.workingBlocks)
                }
                XCTAssertNotEqual(session.lastTerminalCommitRevision, openingTerminalRevision)
                if cancel {
                    XCTAssertEqual(session.lastTerminalCommitRevision?.terminalState, .cancelled)
                    XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, owner)
                    XCTAssertNil(session.activeRunOwnership)
                    XCTAssertFalse(session.terminalCommitInProgress)
                    let revision = session.lastTerminalCommitRevision
                    await vm.cancelAgentRun(tabID: session.tabID, completion: .terminalPublished)
                    XCTAssertEqual(session.lastTerminalCommitRevision, revision, "Duplicate Stop must not create a second terminal revision")
                    let expectedThrough = openingFacts.settledThrough + 1
                    XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: expectedThrough, ordinaryThrough: expectedThrough))
                }
                if let reply { XCTAssertTrue(session.items.contains { $0.text == reply && $0.sequenceIndex >= attemptStart }, "The reply survives terminal and cancellation settlement") }
                let stamped = session.items.filter { $0.sequenceIndex >= attemptStart && $0.quietCheckInWakeID != nil && $0.quietCheckInWakeID == ownedWake }
                for foreign in foreignMembers {
                    XCTAssertEqual(session.items.first { $0.id == foreign.id }?.quietCheckInWakeID, foreign.quietCheckInWakeID)
                }
                XCTAssertEqual(stamped.isEmpty, !quiet, "Production terminal must stamp exactly qualified members")
                if quiet {
                    let wake = try XCTUnwrap(stamped.first?.quietCheckInWakeID)
                    XCTAssertTrue(stamped.allSatisfy { $0.quietCheckInWakeID == wake })
                    XCTAssertFalse(stamped.contains { $0.kind == .user || $0.text == "ordinary baseline conclusion" })
                    XCTAssertNotNil(session.transcript.turns.last?.quietLocal)
                }
                await cleanup()
            } catch {
                await cleanup()
                throw error
            }
        }

        /// Opt-in diagnostic/measurement entry points share this exact owner-to-quiescence path.
        /// Other overseers retain real queues but have automatic admission disabled.
        private struct W3CauseClose {
            let endpoint: DomainAgentSessionLinkEndpointIdentity
            let before: AgentRunQuietFacts
            let after: AgentRunQuietFacts
            let sourceSequence: UInt64
            let terminalCommit: UUID
            let label: String

            var isQuiet: Bool {
                after.ordinaryThrough == before.ordinaryThrough
            }
        }

        /// Two sessions oversee each other. Only provider/socket doubles and deterministic scheduling
        /// gates are test-owned; settlement is not injected.
        func w3RegisteredRing(
            window: WindowState, first: AgentTabSession, second: AgentTabSession,
            firstConnection: PersistentMCPTestEndpoint, firstProvider: HeldDiscoveryProvider,
            firstPolicy: MCPRunRoutingCleanupReceipt?
        ) async throws {
            let vm = await MainActor.run { window.agentModeViewModel }
            _ = await vm.test_initializeRunService()
            let bridge = AgentSessionLinkRuntimeBridge.shared
            let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
            let manager = ServerNetworkManager.shared
            let origin = vm.test_runtimeHost
            let routingOwner = origin.workspaceActivation == nil ? nil : origin.route
            let firstKind = first.selectedAgent
            second.selectedAgent = firstKind == .claudeCode ? .codexExec : .claudeCode
            let secondRun = UUID()
            second.installRunID(secondRun)
            let secondClient = second.selectedAgent == .claudeCode ? AgentProviderKind.claudeMCPClientID : AgentProviderKind.codexMCPClientID
            let secondProvider = HeldDiscoveryProvider()
            var secondConnection: PersistentMCPTestEndpoint?
            var secondPolicy: MCPRunRoutingCleanupReceipt?
            var reverseGrant: DomainAgentSessionLinkReference?
            var frameGate: TestReleaseFence?
            var gatedRefresh: Task<Void, Never>?
            let peers = [first, second]
            let ids = Set(peers.compactMap { $0.activeAgentSessionID })
            var accepted: [String] = []
            var codexControllers: [MonitorFakeCodexController] = []
            var closes: [W3CauseClose] = []
            var edgeCauses: [String: W3CauseClose] = [:]
            var reservationCauses: [UUID: W3CauseClose] = [:]
            // Test audit of actual accepted receipt cutoffs; never used for production admission.
            var paidCutoffs: [DomainAgentSessionLinkReference: UInt64] = [:]
            var quietCausedAccepted = 0
            var seedCausedAccepted = 0
            var seedDebtPaid: Set<DomainAgentSessionLinkReference> = []
            var controlCausedAccepted = 0
            var sampleCount = 0
            func edgeKey(_ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot, _ entry: AgentSessionLinkPassiveStatusNotices.PendingEntry) -> String {
                "\(snapshot.observerEndpoint.sessionID):\(snapshot.queueEpoch):\(entry.reference.linkID):\(entry.reference.generation):\(entry.edgeSequence):\(String(describing: entry.ordinaryThrough))"
            }
            func recordClose(_ session: AgentTabSession, before: AgentRunQuietFacts, label: String) async throws -> W3CauseClose {
                let endpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: session.tabID)
                let after = try XCTUnwrap(session.quietLedger.facts)
                let observed = await authority.observationSnapshot(forTargetEndpoint: endpoint)
                let envelope = try XCTUnwrap(observed)
                let revision = try XCTUnwrap(session.lastTerminalCommitRevision)
                XCTAssertEqual(envelope.runFacts, AgentRunQuietFacts(settledThrough: after.settledThrough, ordinaryThrough: after.ordinaryThrough, supplementalNeedsUser: false))
                XCTAssertEqual(envelope.snapshot.status, .idle)
                XCTAssertEqual(after.settledThrough, before.settledThrough + 1)
                let close = W3CauseClose(endpoint: endpoint, before: before, after: after, sourceSequence: envelope.sourcePublicationSequence, terminalCommit: revision.commitID, label: label)
                closes.append(close)
                print("W3_CAUSE_CLOSE first=\(firstKind.rawValue) source=\(endpoint.sessionID) provider=\(session.selectedAgent.rawValue) publication=\(close.sourceSequence) commit=\(close.terminalCommit) label=\(label) quiet=\(close.isQuiet) settled=\(after.settledThrough) ordinary=\(after.ordinaryThrough)")
                return close
            }
            func auditQueues(trigger: W3CauseClose?) throws {
                for peer in peers {
                    let observerID = try XCTUnwrap(peer.activeAgentSessionID)
                    let snapshot = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkPassiveNoticesBySessionID[observerID])
                    for entry in snapshot.entries where entry.isRoutineWakeEligible {
                        let key = edgeKey(snapshot, entry)
                        if edgeCauses[key] != nil {
                            continue
                        }
                        let paid = paidCutoffs[entry.reference] ?? 0
                        let targetCloses = closes.filter { $0.endpoint == entry.targetEndpoint }
                        let latest = try XCTUnwrap(targetCloses.last, "No actual source close for eligible edge")
                        let cause: W3CauseClose
                        if latest.after.ordinaryThrough > paid {
                            XCTAssertEqual(entry.ordinaryThrough, latest.after.ordinaryThrough, "Attribute only coverage actually carried by the production queue")
                            cause = try XCTUnwrap(targetCloses.last { !$0.isQuiet && $0.after.ordinaryThrough == latest.after.ordinaryThrough }, "Unpaid coverage needs its actual ordinary producer")
                        } else {
                            cause = try XCTUnwrap(trigger, "No unpaid ordinary coverage and no isolated closing publication: cannot attribute")
                            guard cause.endpoint == entry.targetEndpoint, cause.isQuiet, entry.toStatus == .idle else {
                                XCTFail("No isolated quiet closing publication explains this new eligible edge")
                                throw DiscoveryFailure.overseeRefused
                            }
                        }
                        edgeCauses[key] = cause
                        print("W3_CAUSE_EDGE first=\(firstKind.rawValue) observer=\(observerID) target=\(entry.targetSessionID) link=\(entry.reference.linkID) generation=\(entry.reference.generation) queueEpoch=\(snapshot.queueEpoch) queueRevision=\(snapshot.queueRevision) edge=\(entry.edgeSequence) change=\(entry.changeSequence) from=\(entry.fromStatus) to=\(entry.toStatus) opening=\(String(describing: entry.openingSettledThrough)) cutoff=\(String(describing: entry.receiptSettledThrough)) paid=\(paid) ordinary=\(String(describing: entry.ordinaryThrough)) cause=\(cause.label) causePublicationWitness=\(cause.sourceSequence) causeCommit=\(cause.terminalCommit) quietCause=\(cause.isQuiet)")
                    }
                    if let pending = peer.oversight.pendingAutoWake, reservationCauses[pending.wakeID] == nil {
                        let edge = try XCTUnwrap(pending.wakeFingerprint?.edges.first)
                        let entry = try XCTUnwrap(snapshot.entries.first { $0.reference == edge.reference && $0.edgeSequence == edge.edgeSequence && $0.ordinaryThrough == edge.ordinaryThrough })
                        let cause = try XCTUnwrap(edgeCauses[edgeKey(snapshot, entry)], "New actual reservation needs an attributable eligible edge")
                        reservationCauses[pending.wakeID] = cause
                        print("W3_CAUSE_RESERVE first=\(firstKind.rawValue) observer=\(observerID) wake=\(pending.wakeID) link=\(entry.reference.linkID) edge=\(entry.edgeSequence) queueRevision=\(snapshot.queueRevision) cause=\(cause.label) causePublicationWitness=\(cause.sourceSequence) causeCommit=\(cause.terminalCommit) quietCause=\(cause.isQuiet)")
                    }
                }
            }
            let cleanup: @AgentSessionActor () async -> Void = {
                bridge.test_afterPassiveObservationSnapshot = nil
                bridge.test_onPassiveSample = nil
                frameGate?.release()
                await gatedRefresh?.value
                for session in peers {
                    session.oversight.autoWakeOnUpdates = false
                    session.oversight.pendingAutoWake?.task?.cancel()
                }
                if let reverseGrant {
                    await bridge.revokeLink(linkID: reverseGrant.linkID, generation: reverseGrant.generation)
                }
                await secondProvider.shutdown()
                if let secondConnection {
                    secondConnection.client.close()
                    await secondConnection.connectionManager.stop()
                    await manager.debugRemoveConnection(secondConnection.connectionID)
                }
                if let secondPolicy {
                    await manager.cleanupRunRoutingState(ownedBy: secondPolicy)
                } else {
                    await manager.clearClientConnectionPolicy(for: secondClient, windowID: origin.routeID, runID: secondRun)
                    await manager.cleanupRunRoutingState(for: secondRun, windowID: origin.routeID)
                }
            }
            do {
                for session in peers {
                    session.runState = .completed
                    session.isPreparingInitialWorktree = true // Hold automatic preparation, not admission.
                    session.oversight.autoWakeOnUpdates = false
                    session.oversight.routineWakeIntervalEnabled = false
                }
                guard case .added = try await bridge.addMonitorLink(observerSessionID: XCTUnwrap(second.activeAgentSessionID), rawTargetSessionID: XCTUnwrap(first.activeAgentSessionID).uuidString) else {
                    throw DiscoveryFailure.overseeRefused
                }
                let links = try await authority.links(forObserver: XCTUnwrap(second.activeAgentSessionID))
                let reverse = try XCTUnwrap(links.items.first)
                reverseGrant = .init(linkID: reverse.linkID, generation: reverse.generation)
                if routingOwner != nil {
                    _ = try XCTUnwrap(firstPolicy, "Both reciprocal providers must have their own registration")
                    _ = second.beginRunAttempt(source: "W3 reciprocal catalog setup")
                }
                let registration = await manager.installClientConnectionPolicy(
                    for: secondClient, windowID: origin.routeID,
                    restrictedTools: AgentModeMCPToolPolicy.restrictedTools, oneShot: true,
                    reason: "W3 assembled reciprocal fake route", ttl: 60, tabID: second.tabID,
                    runID: secondRun, additionalTools: nil, purpose: .agentModeRun,
                    taskLabelKind: nil, allowsAgentExternalControlTools: false,
                    routingOwner: routingOwner,
                    originatingContextSource: routingOwner == nil ? nil : origin.originatingContextSource
                )
                if routingOwner != nil { secondPolicy = try XCTUnwrap(registration) }
                let connection = try await PersistentMCPTestEndpoint.make(
                    label: "w3-reciprocal-provider", networkManager: manager, clientName: secondClient,
                    requiredToolNames: [MCPWindowToolName.readFile]
                )
                secondConnection = connection
                await secondProvider.attach(connection)
                let connections = [firstConnection, connection]
                let policies = [firstPolicy, secondPolicy]
                let providers = [firstProvider, secondProvider]
                for (index, session) in peers.enumerated() {
                    if session.selectedAgent == .claudeCode {
                        session.claudeController = providers[index]
                    }
                    let listed = try await providers[index].listTools()
                    XCTAssertTrue(listed.contains(MCPWindowToolName.agentSessionLink))
                }
                await bridge.test_settleProjections()
                await bridge.test_settleTargetPublications()
                for peer in peers {
                    XCTAssertEqual(peer.quietLedger.facts, .zero, "New exact grants baseline at live zero before any seed")
                    XCTAssertTrue(try XCTUnwrap(vm.test_linkExecution.agentSessionLinkPassiveNoticesBySessionID[XCTUnwrap(peer.activeAgentSessionID)]).entries.isEmpty)
                }
                bridge.test_onPassiveSample = { sample in
                    sampleCount += 1
                    print("W3_CAUSE_SAMPLE first=\(firstKind.rawValue) ordinal=\(sampleCount) link=\(sample.reference.linkID) target=\(sample.targetSessionID) status=\(sample.status) facts=\(String(describing: sample.runFacts))")
                }
                // Two ordinary seeds make both provider orders executable without injecting a
                // passive queue/facts value.
                for (index, session) in peers.enumerated() {
                    let before = try XCTUnwrap(session.quietLedger.facts)
                    // On an independent route the actual initial attempt already admitted
                    // to this socket is the first measured ordinary turn, not a prior close.
                    let seedAttempt = try policies[index].map { _ in try XCTUnwrap(session.activeRunOwnership) }
                    session.runState = .running
                    try await w2TokenTerminal(
                        window: window, session: session, connection: connections[index],
                        runID: XCTUnwrap(session.runID), reply: "Finished the work.",
                        admittedPolicy: policies[index], fixtureInitialOwner: seedAttempt
                    )
                    await bridge.test_settleTargetPublications()
                    let seed = try await recordClose(session, before: before, label: "initial-ordinary-debt")
                    XCTAssertFalse(seed.isQuiet)
                    await bridge.test_refreshStatus(sessionIDs: ids)
                    try auditQueues(trigger: seed)
                }
                for session in peers {
                    session.oversight.autoWakeOnUpdates = true
                }
                await bridge.test_refreshStatus(sessionIDs: ids)
                try auditQueues(trigger: nil)
                var didOrdinaryControl = false
                // Bounded observation horizon, not an accepted-count or drain-length oracle.
                for step in 0 ..< 8 {
                    if peers.allSatisfy({ $0.oversight.pendingAutoWake == nil }) {
                        if didOrdinaryControl {
                            break
                        }
                        didOrdinaryControl = true
                        let before = try XCTUnwrap(first.quietLedger.facts)
                        first.runState = .running
                        try await w2TokenTerminal(
                            window: window, session: first, connection: firstConnection,
                            runID: XCTUnwrap(first.runID), reply: "Finished the work.", admittedPolicy: firstPolicy
                        )
                        await bridge.test_settleTargetPublications()
                        let control = try await recordClose(first, before: before, label: "ordinary-close-control")
                        XCTAssertFalse(control.isQuiet)
                        await bridge.test_refreshStatus(sessionIDs: ids)
                        try auditQueues(trigger: control)
                        XCTAssertNotNil(second.oversight.pendingAutoWake, "A new ordinary close must still reserve the reciprocal observer")
                    }
                    let preferred = step % 2
                    let index = peers[preferred].oversight.pendingAutoWake != nil ? preferred : 1 - preferred
                    let session = peers[index]
                    guard let reserved = session.oversight.pendingAutoWake else { break }
                    reserved.task?.cancel()
                    session.isPreparingInitialWorktree = false
                    let claim = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkPromptClaim(for: session, dispatchID: .autoWake(wakeID: reserved.wakeID)))
                    XCTAssertTrue(claim.routineQuietCheckIn, "Actual initially idle claim without attention")
                    XCTAssertNotNil(vm.test_linkExecution.agentSessionLinkPrepareAutoWakeDispatch(wakeID: reserved.wakeID, endpoint: reserved.observerEndpoint))
                    let snapshot = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkPassiveNoticesBySessionID[XCTUnwrap(session.activeAgentSessionID)])
                    let edge = try XCTUnwrap(reserved.wakeFingerprint?.edges.first)
                    let entry = try XCTUnwrap(snapshot.entries.first { $0.reference == edge.reference && $0.edgeSequence == edge.edgeSequence && $0.ordinaryThrough == edge.ordinaryThrough })
                    XCTAssertTrue(entry.isRoutineWakeEligible)
                    let coverageCause = try XCTUnwrap(edgeCauses[edgeKey(snapshot, entry)], "Physical claim needs an attributed actual eligibility edge")
                    let cause = try XCTUnwrap(reservationCauses[reserved.wakeID], "Preserve the actual reservation's original cause even if newer debt hitchhikes")
                    let delivered = try XCTUnwrap(claim.passive?.receipt.deliveredStatuses.first { $0.reference == entry.reference && $0.targetEndpoint == entry.targetEndpoint })
                    XCTAssertEqual(delivered.changeSequence, entry.changeSequence)
                    let owner = session.beginRunAttempt(source: "W3.assembled-physical")
                    if let policy = policies[index] {
                        try renewFixtureAttempt(owner, session: session, host: origin, connectionID: connections[index].connectionID, policy: policy)
                    }
                    if session.selectedAgent == .claudeCode {
                        await providers[index].attach(connections[index])
                        session.claudeController = providers[index]
                        let binding = origin.providerBindingService
                        let preferences = binding.preferences
                        let runtime = ClaudeControllerLaunchPolicy.resolve(
                            permissionMode: binding.runtimePermission(for: session.selectedAgent, profile: session.permissionProfile).claudePermissionMode,
                            profile: session.permissionProfile, defaults: preferences.defaults, securePermissions: preferences.securePermissions
                        )
                        let permission = ClaudeAgentToolPreferences.resolvePermissionMode(
                            requestedMode: runtime.permissionMode ?? session.permissionProfile.claudePermissionMode,
                            agentKind: session.selectedAgent, selectedModelRaw: session.selectedModelRaw,
                            unsupportedAutoFallback: session.parentSessionID == nil ? .autoApproveEdits : .fullAccess
                        )
                        let workspacePath = try await MainActor.run { try vm.effectiveWorkspacePath(for: session) }
                        origin.claudeCoordinator.test_setControllerLaunchSettings(.init(
                            runtimeVariant: session.selectedAgent.claudeRuntimeVariant ?? .standard,
                            workspacePath: workspacePath,
                            permissionMode: permission.effectiveMode, allowNativeBashTool: runtime.allowNativeBashTool,
                            mcpStrictMode: runtime.mcpStrictMode
                        ), for: session)
                        session.runState = .running
                        let intent = try ClaudeNativeSessionIntent.runAttempt(ownership: owner, runID: XCTUnwrap(session.runID))
                        let outcome = await origin.claudeCoordinator.test_sendClaudeNativeMessage(session: session, text: "", attachments: [], intent: intent, allowsCatalogRouteControllerRecovery: false)
                        guard outcome == .sent else {
                            XCTFail("W3 fixture Claude physical call refused: \(outcome)")
                            throw DiscoveryFailure.overseeRefused
                        }
                    } else {
                        let controller = MonitorFakeCodexController(dispatches: MonitorCodexDispatchRecorder())
                        codexControllers.append(controller)
                        controller.setStartOrResumeHook { _ = try? await providers[index].listTools() }
                        _ = try await controller.startOrResume(existing: nil, baseInstructions: "", model: nil, reasoningEffort: nil, serviceTier: nil)
                        let codexWorkspacePaths = try await MainActor.run { try vm.codexRuntimeWorkspacePaths(for: session) }
                        session.codexController = controller
                        session.codexNeedsReconnect = false
                        session.codexConversationID = "monitor-thread"
                        session.codexControllerPermissionProfile = session.permissionProfile
                        session.codexControllerTaskLabelKind = session.mcpControlContext?.taskLabelKind
                        session.codexControllerWorkspacePaths = codexWorkspacePaths
                        session.codexControllerFeatureState = .init(
                            computerUseEnabled: false, goalSupportEnabled: CodexGoalSupport.isEnabled,
                            reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled, memoriesEnabled: CodexMemories.isEnabled,
                            capabilities: origin.providerBindingService.codexCapabilitiesForLaunch(isMCPRelated: session.isMCPRelated)
                        )
                        let outcome = await origin.codexCoordinator.test_sendCodexNativeMessage(session: session, ownership: session.activeRunOwnership ?? session.beginRunAttempt(source: "test.codex.send"), text: "", attachments: [])
                        guard outcome == .sent else {
                            XCTFail("W3 fixture Codex physical call refused: \(outcome)")
                            throw DiscoveryFailure.overseeRefused
                        }
                        XCTAssertEqual(controller.startedTurns.count + controller.steeredTurns.count, 1)
                    }
                    XCTAssertTrue(session.liveItemIDs.contains(reserved.wakeID), "Count only actual native acceptance and its captured claim marker")
                    XCTAssertNotNil(session.quietLedger.routineWakeID(owner: owner))
                    accepted.append(session.selectedAgent.rawValue)
                    if cause.isQuiet {
                        quietCausedAccepted += 1
                    } else if cause.label == "initial-ordinary-debt" {
                        seedCausedAccepted += 1
                    } else if cause.label == "ordinary-close-control" {
                        controlCausedAccepted += 1
                    }
                    print("W3_CAUSE_ACCEPT first=\(firstKind.rawValue) step=\(step) observer=\(session.activeAgentSessionID!) provider=\(session.selectedAgent.rawValue) wake=\(reserved.wakeID) link=\(entry.reference.linkID) edge=\(entry.edgeSequence) queueEpoch=\(snapshot.queueEpoch) queueRevision=\(snapshot.queueRevision) receiptChange=\(delivered.changeSequence) receiptCutoff=\(String(describing: delivered.settledThrough)) cause=\(cause.label) causeSource=\(cause.endpoint.sessionID) causePublicationWitness=\(cause.sourceSequence) causeCommit=\(cause.terminalCommit) causeSettled=\(cause.after.settledThrough) causeOrdinary=\(cause.after.ordinaryThrough) quietCause=\(cause.isQuiet) coverageCause=\(coverageCause.label) coveragePublicationWitness=\(coverageCause.sourceSequence)")
                    for status in claim.passive?.receipt.deliveredStatuses ?? [] {
                        guard let cutoff = status.settledThrough else { continue }
                        paidCutoffs[status.reference] = max(paidCutoffs[status.reference] ?? 0, cutoff)
                        if let seed = closes.first(where: { $0.endpoint == status.targetEndpoint && $0.label == "initial-ordinary-debt" }), cutoff >= seed.after.ordinaryThrough {
                            seedDebtPaid.insert(status.reference)
                        }
                    }
                    session.isPreparingInitialWorktree = true
                    let targetEndpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: session.tabID)
                    try await AsyncTestWait.waitUntil("W3 running pair accepted before delayed observer sample") {
                        await bridge.test_pairedRunStatus(for: targetEndpoint) == .running
                    }
                    await bridge.test_settleTargetPublications()
                    let openingObservation = await authority.observationSnapshot(forTargetEndpoint: targetEndpoint)
                    let opening = try XCTUnwrap(openingObservation)
                    let sourceBefore = try XCTUnwrap(session.quietLedger.facts)
                    XCTAssertEqual(opening.snapshot.status, .running)
                    XCTAssertEqual(opening.runFacts, AgentRunQuietFacts(settledThrough: sourceBefore.settledThrough, ordinaryThrough: sourceBefore.ordinaryThrough, supplementalNeedsUser: false))
                    // Capture an accepted opening pair, suspend its application, then accept the
                    // closing pair first. Existing serial refresh must consume both coherently.
                    let gate = TestReleaseFence(name: "W3 sampled opening pair held across terminal publication")
                    frameGate = gate
                    var armed = true
                    bridge.test_afterPassiveObservationSnapshot = { endpoint in
                        guard endpoint == targetEndpoint, armed else { return }
                        armed = false
                        await gate.enterAndWait()
                    }
                    let peerID = try XCTUnwrap(peers[1 - index].activeAgentSessionID)
                    gatedRefresh = Task { @AgentSessionActor in await bridge.test_refreshStatus(sessionIDs: [peerID]) }
                    guard await gate.waitUntilEntered() else { throw CancellationError() }
                    try await w2TokenTerminal(
                        window: window, session: session, connection: connections[index],
                        runID: XCTUnwrap(session.runID), delayed: true, w3Owner: owner
                    )
                    try await AsyncTestWait.waitUntil("W3 closing pair accepted while older opening sample is held") {
                        let status = await bridge.test_pairedRunStatus(for: targetEndpoint)
                        let facts = await bridge.test_pairedRunFacts(for: targetEndpoint)
                        let expectedFacts = await AgentSessionActor.run {
                            session.quietLedger.facts.flatMap {
                                AgentRunQuietFacts(settledThrough: $0.settledThrough, ordinaryThrough: $0.ordinaryThrough, supplementalNeedsUser: false)
                            }
                        }
                        return status == .idle && facts == expectedFacts
                    }
                    let close = try await recordClose(session, before: sourceBefore, label: "token")
                    XCTAssertGreaterThan(close.sourceSequence, opening.sourcePublicationSequence)
                    print("W3_CAUSE_PAIR first=\(firstKind.rawValue) step=\(step) target=\(targetEndpoint.sessionID) heldOpeningPublication=\(opening.sourcePublicationSequence) closingPublication=\(close.sourceSequence) heldOpeningFacts=\(String(describing: opening.runFacts)) closingFacts=\(close.after)")
                    bridge.test_afterPassiveObservationSnapshot = nil
                    gate.release()
                    await gatedRefresh?.value
                    gatedRefresh = nil
                    await bridge.test_settleTargetPublications()
                    await bridge.test_refreshStatus(sessionIDs: ids)
                    try auditQueues(trigger: close)
                    let owed = peers.map { peer in vm.test_linkExecution.agentSessionLinkPassiveNoticesBySessionID[peer.activeAgentSessionID!]?.entries.filter(\.isRoutineWakeEligible).count ?? 0 }
                    print("W3_CAUSE_STEP first=\(firstKind.rawValue) step=\(step) accepted=\(accepted) eligible=\(owed) pending=\(peers.map { $0.oversight.pendingAutoWake != nil })")
                }
                for _ in 0 ..< 4 {
                    await bridge.test_refreshStatus(sessionIDs: ids)
                }
                let pending = peers.count(where: { $0.oversight.pendingAutoWake != nil })
                let eligible = peers.reduce(0) { count, session in
                    count + (vm.test_linkExecution.agentSessionLinkPassiveNoticesBySessionID[session.activeAgentSessionID!]?.entries.filter(\.isRoutineWakeEligible).count ?? 0)
                }
                try auditQueues(trigger: nil)
                var quietCausedPending = 0
                for peer in peers where peer.oversight.pendingAutoWake != nil {
                    if let wakeID = peer.oversight.pendingAutoWake?.wakeID, reservationCauses[wakeID]?.isQuiet == true {
                        quietCausedPending += 1
                    }
                }
                print("W3_CAUSE_OUTCOME first=\(firstKind.rawValue) acceptedPhysical=\(accepted.count) sequence=\(accepted) quietCausedAccepted=\(quietCausedAccepted) quietCausedPending=\(quietCausedPending) seedCausedAccepted=\(seedCausedAccepted) seedDebtsPaid=\(seedDebtPaid.count) ordinaryControlCausedAccepted=\(controlCausedAccepted) samples=\(sampleCount) pending=\(pending) eligible=\(eligible)")
                XCTAssertEqual(quietCausedAccepted, 0, "No accepted reciprocal routine wake may be caused by a quiet close")
                XCTAssertEqual(quietCausedPending, 0, "No reciprocal reservation may be caused by a quiet close")
                XCTAssertEqual(seedDebtPaid.count, 2, "Initial ordinary debts are paid only through their actual frozen receipts")
                XCTAssertGreaterThanOrEqual(controlCausedAccepted, 1, "The isolated ordinary-close control must actually wake its reciprocal observer")
                await cleanup()
            } catch {
                await cleanup()
                throw error
            }
        }

        private func exercisePeriodicQuietHandoff(
            window: WindowState, session: AgentTabSession, endpoint: DomainAgentSessionLinkEndpointIdentity,
            connection: PersistentMCPTestEndpoint, runID: UUID,
            admittedPolicy: MCPRunRoutingCleanupReceipt
        ) async throws {
            let vm = await MainActor.run { window.agentModeViewModel }
            let runtime = vm.test_linkExecution
            let originalLiveness = runtime.agentSessionLinkPeriodicObserverIsLive
            let originalEnabled = session.oversight.periodicIdleWakeEnabled
            runtime.agentSessionLinkPeriodicObserverIsLive = { $0 == endpoint }
            session.oversight.periodicIdleWakeEnabled = true
            defer {
                session.oversight.pendingAutoWake = nil
                session.oversight.periodicIdleWakeEnabled = originalEnabled
                runtime.agentSessionLinkPeriodicObserverIsLive = originalLiveness
            }
            session.appendItem(.user("Earlier request", sequenceIndex: session.nextSequenceIndex))
            session.appendItem(.assistant("Earlier answer", sequenceIndex: session.nextSequenceIndex))
            session.runState = .completed
            vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
            for hasWork in [true, false] {
                let owner = session.beginRunAttempt(source: "periodic-quiet-fixture")
                try renewFixtureAttempt(owner, session: session, host: vm.test_runtimeHost, connectionID: connection.connectionID, policy: admittedPolicy)
                let wakeID = UUID()
                let dispatch = AgentSessionLinkPromptDispatchID.claudeNativeSend(UUID())
                session.oversight.pendingAutoWake = .init(
                    wakeID: wakeID, observerEndpoint: endpoint, queueEpoch: nil, queueRevision: 0,
                    wakeFingerprint: nil, admissionBasis: .periodic, attemptedFingerprint: nil,
                    physicalOutcome: .notAttempted, phase: .preparingDispatch, task: nil
                )
                let context = AgentSessionLinkDispatchContext(session: session, dispatchID: dispatch)
                XCTAssertTrue(context.isPeriodic)
                let proof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: nil)
                XCTAssertTrue(runtime.agentSessionLinkAcquireAutoWakePhysicalDispatch(for: session, dispatchID: dispatch))
                if hasWork {
                    session.noteAcceptedTaskInput()
                }
                let released = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: dispatch, claim: nil, proof: proof)
                XCTAssertFalse(released.mustAbortDispatch)
                XCTAssertNil(released.claim)
                XCTAssertEqual(
                    released.message(AgentMessage(systemPrompt: "fixture", userMessage: AgentSessionLinkExecutionRuntime.periodicWakeMessage)).userMessage.contains(AgentSessionLinkPrompts.routineQuietWakeInstruction(for: .claudeCode)),
                    !hasWork
                )
                XCTAssertEqual(session.quietLedger.routineWakeID(owner: owner), hasWork ? nil : wakeID)
                runtime.acceptAgentSessionLinkDispatch(session: session, context: context, claim: nil)
                XCTAssertNil(session.oversight.pendingAutoWake)
                if hasWork {
                    XCTAssertTrue(session.endRunAttempt(ifCurrent: owner, source: "periodic-quiet-fixture"))
                } else {
                    try await w2TokenTerminal(window: window, session: session, connection: connection, runID: runID, w3Owner: owner)
                }
            }
        }

        func w2RoutineClaim(
            vm: AgentModeViewModel, session: AgentTabSession, endpoint: DomainAgentSessionLinkEndpointIdentity
        ) throws -> (AgentRunOwnership, AgentSessionLinkPromptDispatchID, AgentSessionLinkOutboundPromptClaim) {
            session.runState = .idle
            let inventory = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkPromptInventoryBySessionID[endpoint.sessionID])
            let wake = UUID()
            let snapshot = AgentSessionLinkPassiveStatusNotices.Snapshot(observerEndpoint: endpoint, queueEpoch: UUID(), queueRevision: 1, linkSetRevision: inventory.inventory.linkSetRevision, isEnabled: true, isDeliverable: true, entries: [], unacknowledgedOverflowCount: 1, overflowProduced: 1)
            vm.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
            session.oversight.pendingAutoWake = .init(wakeID: wake, observerEndpoint: endpoint, queueEpoch: snapshot.queueEpoch, queueRevision: 1, wakeFingerprint: nil, admissionBasis: .routineStatusOrOverflow, attemptedFingerprint: nil, physicalOutcome: .notAttempted, phase: .preparingDispatch, task: nil)
            let dispatch = AgentSessionLinkPromptDispatchID.autoWake(wakeID: wake)
            let claim = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkPromptClaimOutcome(for: session, dispatchID: dispatch).claim)
            XCTAssertTrue(claim.routineQuietCheckIn)
            XCTAssertTrue(claim.fragment.contains(AgentSessionLinkPrompts.routineQuietWakeInstruction(for: .claudeCode)))
            // The production wire policy captures the held attempt. The claim test varies
            // attention, not the transport owner underneath the provider.
            let owner = try XCTUnwrap(session.activeRunOwnership)
            session.quietLedger.markRoutineWake(owner: owner, wakeID: wake)
            session.runState = .running
            return (owner, dispatch, claim)
        }

        func w2LateAttention(
            window: WindowState, session: AgentTabSession, target: AgentTabSession,
            endpoint: DomainAgentSessionLinkEndpointIdentity
        ) async throws {
            let vm = await MainActor.run { window.agentModeViewModel }
            let (owner, dispatch, original) = try w2RoutineClaim(vm: vm, session: session, endpoint: endpoint)
            defer { session.oversight.pendingAutoWake = nil }
            let proof = await vm.test_linkExecution.agentSessionLinkProveProviderInput(for: session, claim: original)
            XCTAssertFalse(session.quietLedger.hasOrdinaryOccurrence(owner: owner))
            let previous = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkPassiveNoticesBySessionID[endpoint.sessionID])
            let inventory = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkPromptInventoryBySessionID[endpoint.sessionID])
            let item = try XCTUnwrap(inventory.inventory.items.first)
            let reference = try XCTUnwrap(item.reference)
            let targetEndpoint = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: target.tabID))
            let attention = AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest(
                occurrence: .init(queueEpoch: previous.queueEpoch, reference: reference, attentionSequence: 1),
                targetEndpoint: targetEndpoint, targetSessionID: targetEndpoint.sessionID,
                requestedAt: .distantPast, status: .idle
            )
            vm.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(.init(
                observerEndpoint: endpoint, queueEpoch: previous.queueEpoch, queueRevision: previous.queueRevision + 1,
                linkSetRevision: previous.linkSetRevision, isEnabled: true, isDeliverable: true,
                entries: previous.entries, attentionRequests: [attention],
                unacknowledgedOverflowCount: previous.unacknowledgedOverflowCount, overflowProduced: previous.overflowProduced
            ), to: endpoint)
            session.oversight.pendingAutoWake?.phase = .dispatching
            let released = vm.test_linkExecution.agentSessionLinkHandoffProviderInput(for: session, dispatchID: dispatch, claim: original, proof: proof)
            XCTAssertFalse(released.mustAbortDispatch)
            XCTAssertFalse(try XCTUnwrap(released.claim).routineQuietCheckIn)
            XCTAssertEqual(released.claim?.passive?.receipt.deliveredAttentionOccurrences, [attention.occurrence])
            XCTAssertFalse(released.text("").contains(AgentSessionLinkPrompts.routineQuietWakeInstruction(for: .claudeCode)))
            XCTAssertTrue(session.quietLedger.hasOrdinaryOccurrence(owner: owner), "The actual attention-bearing release, not the earlier reservation, decides quiet qualification")
        }

        /// These controls simulate decoded successor events instead of driving the native
        /// turn listener. Admit that attempt on the original real socket through the same
        /// exact writer and policy check, never by changing the captured context directly.
        private func renewFixtureAttempt(
            _ owner: AgentRunOwnership, session: AgentTabSession, host: AgentSessionRuntimeHost,
            connectionID: UUID, policy: MCPRunRoutingCleanupReceipt
        ) throws {
            guard session.isCurrentRunAttemptForCurrentBinding(owner),
                  let sessionID = session.activeAgentSessionID, let runID = session.runID,
                  case let .unique(writer) = host.scope.resolveWriter(sessionID: sessionID), writer.session === session,
                  host.route.runRouteBindings.connectionID(forRunID: runID) == connectionID,
                  host.route.renewAdoptedProviderAttempt(runID: runID, tabID: session.tabID, writer: writer.identity, attemptID: owner.attemptID, receipts: [policy])
            else {
                XCTFail("The simulated successor must renew the exact provider registration")
                throw CancellationError()
            }
        }
    }
#endif
