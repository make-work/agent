import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptShared
import XCTest

#if DEBUG
    @MainActor
    final class MCPRunCatalogListRaceTests: XCTestCase {
        private func withVerifiedAntigravityWarmRun(
            _ body: (
                ServerNetworkManager,
                AgentTabSession,
                AgentSessionRuntimeHost,
                PersistentMCPTestEndpoint,
                MCPRunRoutingCleanupReceipt,
                AgentSessionLinkRunCatalogRouteToken
            ) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let mcpFixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = mcpFixture.networkManager
                let wasEnabled = await manager.isEnabledState
                await manager.setEnabled(true)
                var preparedEndpoint: PersistentMCPTestEndpoint?
                var preparedReceipt: MCPRunRoutingCleanupReceipt?
                let cleanup: @MainActor () async -> Void = {
                    await manager.debugSetSessionLinkCatalogEndpointsForTesting(anyActive: nil, outbound: nil)
                    if let preparedReceipt {
                        await manager.cleanupRunRoutingState(ownedBy: preparedReceipt)
                    }
                    if let preparedEndpoint {
                        preparedEndpoint.client.close()
                        await preparedEndpoint.connectionManager.stop()
                        await manager.debugRemoveConnection(preparedEndpoint.connectionID)
                        await manager.debugClearPersistedRoutingState(for: preparedEndpoint.clientName)
                    }
                    await manager.setEnabled(wasEnabled)
                    await mcpFixture.cleanup()
                }
                do {
                    let context = mcpFixture.contextA
                    let window = context.window
                    var configured = try XCTUnwrap(window.workspaceManager.workspace(withID: context.workspaceID))
                    let tabIndex = try XCTUnwrap(configured.composeTabs.firstIndex { $0.id == context.tabID })
                    let sessionID = UUID()
                    configured.composeTabs[tabIndex].activeAgentSessionID = sessionID
                    let name = configured.composeTabs[tabIndex].name
                    let workspace = try await mcpFixture.commitCanonicalAgentWorkspace(configured, in: context)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: context.tabID,
                        name: name, agentKind: AgentProviderKind.antigravity.rawValue,
                        autoEditEnabled: false, autoWakeOnOversightUpdates: false
                    ), for: workspace)
                    await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "MCPRunCatalogListRaceTests")
                    window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                    let vm = window.agentModeViewModel
                    let session = await vm.ensureSessionReady(tabID: context.tabID, expectedWorkspaceID: workspace.id)
                    let host = vm.runtimeHost
                    let runID = UUID()
                    await AgentSessionActor.run {
                        session.installRunID(runID)
                        _ = session.beginRunAttempt(source: "catalog race origin")
                        session.runState = .running
                    }
                    WindowStatesManager.shared.attachAgentSessionLinkBridge()
                    let clientName = "antigravity-client"
                    let installed = await manager.installClientConnectionPolicy(
                        for: clientName, windowID: host.routeID, restrictedTools: [],
                        reason: "Catalog race fixture", ttl: 60,
                        tabID: context.tabID, runID: runID, additionalTools: [], purpose: .agentModeRun,
                        allowsAgentExternalControlTools: true, requiresExpectedAgentPID: true,
                        routingOwner: host.route, originatingContextSource: host.originatingContextSource
                    )
                    let receipt = try XCTUnwrap(installed)
                    preparedReceipt = receipt
                    await manager.registerExpectedAgentPID(getpid(), for: clientName, runID: runID, registration: receipt)
                    let endpoint = try await PersistentMCPTestEndpoint.make(
                        label: "catalog-race", networkManager: manager, clientName: clientName,
                        useProductionAgentAdmission: true, verifyHelper: true,
                        requiredToolNames: [MCPWindowToolName.sessionAdmin, MCPWindowToolName.readFile]
                    )
                    preparedEndpoint = endpoint
                    let resolvedRoute = await manager.authoritativeRunCatalogRouteToken(for: runID)
                    let route = try XCTUnwrap(resolvedRoute)
                    await manager.debugSetSessionLinkCatalogEndpointsForTesting(
                        anyActive: [route.observerEndpoint], outbound: [route.observerEndpoint]
                    )
                    _ = try await endpoint.client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    try await body(manager, session, host, endpoint, receipt, route)
                    await cleanup()
                } catch {
                    await cleanup()
                    throw error
                }
            }
        }

        func testPreRouteListRejectedWhenNewerCompleteListLandedOnSameSocket() async throws {
            try await withVerifiedAntigravityWarmRun { manager, session, host, endpoint, initialReceipt, _ in
                let (runID, endedOrigin) = await AgentSessionActor.run { () -> (UUID?, Bool) in
                    let runID = session.runID
                    session.runState = .completed
                    let ended = session.endCurrentRunAttempt(source: "newer completeList origin")
                    return (runID, ended)
                }
                let runIDUnwrapped = try XCTUnwrap(runID)
                XCTAssertTrue(endedOrigin)
                await manager.cleanupRunRoutingState(ownedBy: initialReceipt, completedDeferredTurn: true)

                await AgentSessionActor.run {
                    _ = session.beginRunAttempt(source: "newer completeList successor")
                    session.runState = .running
                }
                let lease = await MCPBootstrapLease(
                    spec: .init(
                        runID: runIDUnwrapped, gateID: UUID(), windowID: host.routeID,
                        tabID: session.tabID, clientName: endpoint.clientName,
                        restrictedTools: [], additionalTools: [], oneShot: true, reason: nil, ttl: 60,
                        purpose: .agentModeRun, taskLabelKind: nil, allowsAgentExternalControlTools: true,
                        requiresExpectedAgentPID: true
                    ),
                    routingOwner: host.route, originatingContextSource: host.originatingContextSource,
                    processRegistrationProvider: { .init(receipt: initialReceipt, pid: getpid()) }
                )

                let routelessGate = MCPExecutionIgnoringCancellationGate()
                let enteredRouteless = expectation(description: "stale pre-route list parked before completion")
                await manager.debugSuspendNextPendingPolicyRouteInstallation()
                await manager.debugSetBeforeRoutelessCatalogListCompletionForTesting(connectionID: endpoint.connectionID) {
                    enteredRouteless.fulfill()
                    await routelessGate.enterAndWait()
                }
                let acquireTask = Task { await lease.acquire() }
                var staleListTask: Task<PersistentMCPTestRPCResponse, Error>?
                do {
                    try await AsyncTestWait.waitUntil("pending policy route installation suspended") {
                        await manager.debugIsPendingPolicyRouteInstallationSuspended()
                    }
                    let client = endpoint.client
                    staleListTask = Task { try await client.request(method: "tools/list", params: [:], timeoutSeconds: 5) }
                    await fulfillment(of: [enteredRouteless], timeout: 5)

                    await manager.debugResumePendingPolicyRouteInstallation()
                    let acquired = await acquireTask.value
                    XCTAssertTrue(acquired)

                    // A fresh routed tools/list now commits a newer complete list on the same socket.
                    let freshResponse = try await client.request(method: "tools/list", params: [:], timeoutSeconds: 5)
                    let freshObject = try MCPExportWatchdogIntegrationTests.responseObject(from: freshResponse)
                    let freshResult = try XCTUnwrap(freshObject["result"] as? [String: Any])
                    let freshTools = try XCTUnwrap(freshResult["tools"] as? [[String: Any]])
                    XCTAssertTrue(freshTools.contains { ($0["name"] as? String) == MCPWindowToolName.readFile })

                    let resolvedFreshProjection = await manager.debugRunCatalogProjection(for: runIDUnwrapped)
                    let freshProjection = try XCTUnwrap(resolvedFreshProjection)
                    XCTAssertTrue(freshProjection.hasUnchangedOffer)

                    // Releasing the stale pre-route list must reject it without clobbering the newer complete one.
                    await routelessGate.release()
                    let pendingStaleTask = try XCTUnwrap(staleListTask)
                    let staleResponse = try await pendingStaleTask.value
                    let staleObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(staleResponse.rawJSON.utf8)) as? [String: Any])
                    XCTAssertNil(staleObject["result"])
                    let staleError = try XCTUnwrap(staleObject["error"] as? [String: Any])
                    XCTAssertTrue((staleError["message"] as? String)?.contains("Tool catalog not ready. Please retry.") == true)

                    let resolvedLatestProjection = await manager.debugRunCatalogProjection(for: runIDUnwrapped)
                    let latestProjection = try XCTUnwrap(resolvedLatestProjection)
                    XCTAssertTrue(latestProjection.hasUnchangedOffer, "A rejected pre-route list must preserve the newer one")
                    XCTAssertEqual(latestProjection.returnedCatalog?[MCPWindowToolName.readFile]?.count, 1)

                    await manager.debugSetBeforeRoutelessCatalogListCompletionForTesting(connectionID: endpoint.connectionID, nil)
                    await lease.cancelAndCleanup()
                } catch {
                    await manager.debugSetBeforeRoutelessCatalogListCompletionForTesting(connectionID: endpoint.connectionID, nil)
                    await manager.debugResumePendingPolicyRouteInstallation()
                    await routelessGate.release()
                    _ = await acquireTask.value
                    _ = try? await staleListTask?.value
                    await lease.cancelAndCleanup()
                    throw error
                }
            }
        }

        func testCatalogSamplingFailsClosedWhenAnAdvertisementChangesMidway() async throws {
            try await withVerifiedAntigravityWarmRun { manager, _, _, endpoint, _, route in
                let inputs = await manager.runCatalogOfferInputs(route: route)
                XCTAssertNotNil(inputs)
                let grants = await manager.liveSessionLinkGrantSnapshot(connectionID: endpoint.connectionID)
                XCTAssertNotNil(grants)
                let change: @Sendable () async -> Void = {
                    await MainActor.run { ServerNetworkManager.catalogAdvertisementDidChange(forSessionIDs: [UUID()]) }
                }
                await manager.debugSetBetweenRunCatalogOfferInputSamplesForTesting(change)
                await manager.debugSetBeforeSessionLinkCatalogRevalidationForTesting(change)
                let changedInputs = await manager.runCatalogOfferInputs(route: route)
                let changedGrants = await manager.liveSessionLinkGrantSnapshot(connectionID: endpoint.connectionID)
                await manager.debugSetBetweenRunCatalogOfferInputSamplesForTesting(nil)
                await manager.debugSetBeforeSessionLinkCatalogRevalidationForTesting(nil)
                XCTAssertNil(changedInputs)
                XCTAssertNil(changedGrants)
            }
        }
    }
#endif
