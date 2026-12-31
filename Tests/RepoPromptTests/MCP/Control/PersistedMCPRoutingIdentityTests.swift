import RepoPromptAgentRuntime
import RepoPromptFileSystem
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
#if DEBUG
    import AppKit
    import Darwin
    import Foundation
    import MCP
    import os
    import RepoPromptAIContracts
    @testable import RepoPromptApp
    import SwiftUI
    import XCTest

    final class PersistedMCPRoutingIdentityTests: XCTestCase {
        @MainActor
        func testAppManagedAdmissionRequiresObservedHelperAndCurrentRunOwnership() async throws {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            WindowStatesManager.shared.registerWindowState(window)
            let clientName = AgentProviderKind.claudeMCPClientID
            let runID = UUID()
            let token = "app-managed-admission-\(runID)"
            addTeardownBlock { @MainActor in
                await manager.clearExpectedAgentPID(getppid(), for: clientName, runID: runID)
                await manager.clearClientConnectionPolicy(for: clientName, windowID: window.windowID, runID: runID)
                await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
                WindowStatesManager.shared.unregisterWindowState(window)
            }

            await manager.registerExpectedAgentPID(getppid(), for: clientName, runID: runID)
            func installPolicy(ttl: TimeInterval = 60) async {
                await manager.installClientConnectionPolicy(
                    for: clientName, windowID: window.windowID,
                    restrictedTools: ["apply_edits"], oneShot: true,
                    ttl: ttl, runID: runID, purpose: .agentModeRun, requiresExpectedAgentPID: true
                )
            }
            await installPolicy()
            // A real MCP initialize with the provider's name reaches the production admission
            // predicate. Only executable verification is substituted: XCTest is not a bundled helper.
            // The socket fixture carries explicit observed identity and uses real process ancestry.
            let initial = try await makeProductionMCPConnection(
                networkManager: manager, clientName: clientName, sessionToken: token,
                requireAppManagedAdmission: true
            )
            addTeardownBlock { await initial.cleanup() }
            func isAdmitted(_ connectionID: UUID, verifiedPID: Int = Int(getpid())) async -> Bool {
                await manager.authorizeAutomaticAppManagedAgentAdmission(
                    connectionID: connectionID, clientName: clientName, verifiedBundledHelperPID: verifiedPID
                )
            }
            let pendingBefore = await manager.debugPendingPolicySnapshot(for: clientName)
            XCTAssertEqual(pendingBefore.count, 1, "Admission must not consume the one-shot routing policy")

            await manager.debugSetObservedPeerPIDForTesting(nil, connectionID: initial.connectionID)
            let missingObserved = await isAdmitted(initial.connectionID)
            XCTAssertFalse(missingObserved, "The fixture's claimed PID must not substitute for observed identity")
            await manager.debugSetObservedPeerPIDForTesting(Int(getpid()), connectionID: initial.connectionID)
            let mismatchedVerification = await isAdmitted(initial.connectionID, verifiedPID: Int(getppid()))
            XCTAssertFalse(mismatchedVerification)

            await manager.clearExpectedAgentPID(getppid(), for: clientName, runID: runID)
            await manager.registerExpectedAgentPID(1, for: clientName, runID: runID)
            let unrelatedSameName = await isAdmitted(initial.connectionID)
            XCTAssertFalse(unrelatedSameName, "A provider display name and unrelated run must still require approval")
            await manager.clearExpectedAgentPID(1, for: clientName, runID: runID)
            await manager.registerExpectedAgentPID(getppid(), for: clientName, runID: runID)

            let initialAuthorized = await isAdmitted(initial.connectionID)
            XCTAssertTrue(initialAuthorized)
            // Both initializes see the same unconsumed one-shot policy. Complete the first
            // before allowing the contender to continue across the approval/policy handoff.
            let contender = try await makeProductionMCPConnection(
                networkManager: manager, clientName: clientName, sessionToken: "contender-\(token)",
                requireAppManagedAdmission: true
            )
            addTeardownBlock { await contender.cleanup() }
            let initialCompleted = await manager.debugCompleteApprovedAgentInitialization(
                clientName: clientName, connectionID: initial.connectionID,
                sessionToken: token, clientPid: Int(getpid())
            )
            XCTAssertTrue(initialCompleted)
            let contenderCompleted = await manager.debugCompleteApprovedAgentInitialization(
                clientName: clientName, connectionID: contender.connectionID,
                sessionToken: "contender-\(token)", clientPid: Int(getpid())
            )
            XCTAssertFalse(contenderCompleted, "Consumed policy must not degrade automatic approval to unrestricted fallback")
            let contenderRun = await manager.debugCachedRunID(for: contender.connectionID)
            XCTAssertNil(contenderRun)
            XCTAssertEqual(window.mcpServer.runRouteBindings.connectionID(forRunID: runID), initial.connectionID)
            let pendingAfter = await manager.debugPendingPolicySnapshot(for: clientName)
            XCTAssertTrue(pendingAfter.isEmpty)

            let unrelatedToken = try await makeProductionMCPConnection(
                networkManager: manager, clientName: clientName, sessionToken: "unrelated-\(token)"
            )
            addTeardownBlock { await unrelatedToken.cleanup() }
            let newTokenAdmitted = await isAdmitted(unrelatedToken.connectionID)
            XCTAssertFalse(newTokenAdmitted, "Ancestry alone must not bypass one-shot policy consumption")
            let reconnect = try await makeProductionMCPConnection(
                networkManager: manager, clientName: clientName, sessionToken: token,
                requireAppManagedAdmission: true
            )
            addTeardownBlock { await reconnect.cleanup() }
            let reconnectAdmitted = await isAdmitted(reconnect.connectionID)
            XCTAssertTrue(reconnectAdmitted, "A live token plus expected ancestry may reconnect")
            let reconnectCompleted = await manager.debugCompleteApprovedAgentInitialization(
                clientName: clientName, connectionID: reconnect.connectionID,
                sessionToken: token, clientPid: Int(getpid())
            )
            XCTAssertTrue(reconnectCompleted)

            await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
            let retiredRun = await isAdmitted(reconnect.connectionID)
            XCTAssertFalse(retiredRun)
            await installPolicy(ttl: -1)
            let expiredPolicy = await isAdmitted(unrelatedToken.connectionID)
            XCTAssertFalse(expiredPolicy)
            await installPolicy()
            let authorizedBeforeRetirement = await isAdmitted(unrelatedToken.connectionID)
            XCTAssertTrue(authorizedBeforeRetirement)
            await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
            let retiredHandoff = await manager.debugCompleteApprovedAgentInitialization(
                clientName: clientName, connectionID: unrelatedToken.connectionID,
                sessionToken: "unrelated-\(token)", clientPid: Int(getpid())
            )
            XCTAssertFalse(retiredHandoff, "Retirement during approval must reject the saved handoff proof")
            let leftoverPolicy = await isAdmitted(unrelatedToken.connectionID)
            XCTAssertFalse(leftoverPolicy, "A leftover queued policy cannot resurrect a retired run")
            await manager.stop()
            let stoppedLifecycle = await isAdmitted(initial.connectionID)
            XCTAssertFalse(stoppedLifecycle)
        }

        @MainActor
        func testExpectedPIDAloneDoesNotJoinEstablishedRunButTokenAndPendingPolicyDo() async {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            WindowStatesManager.shared.registerWindowState(window)
            let clientName = AgentProviderKind.openCodeMCPClientID
            let runID = UUID()
            let initialConnectionID = UUID()
            let secondConnectionID = UUID()
            let reconnectConnectionID = UUID()
            let sessionKey = "expected-pid-affinity-\(runID)"
            let restrictedTools: Set = ["apply_edits"]
            addTeardownBlock { @MainActor in
                await manager.clearExpectedAgentPID(getppid(), for: clientName, runID: runID)
                await manager.clearClientConnectionPolicy(for: clientName, windowID: window.windowID, runID: runID)
                for connectionID in [initialConnectionID, secondConnectionID, reconnectConnectionID] {
                    await manager.removeConnection(connectionID)
                }
                await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
                WindowStatesManager.shared.unregisterWindowState(window)
            }

            // Use this process's real parent to exercise ancestry, without spawning a provider.
            await manager.registerExpectedAgentPID(getppid(), for: clientName, runID: runID)
            func installPolicy() async {
                await manager.installClientConnectionPolicy(
                    for: clientName, windowID: window.windowID,
                    restrictedTools: restrictedTools, oneShot: true,
                    reason: "Expected-PID run affinity regression", ttl: 60,
                    runID: runID, purpose: .agentModeRun, requiresExpectedAgentPID: true
                )
            }
            await installPolicy()
            let initial = await manager.debugApplyPendingPolicy(
                clientName: clientName, connectionID: initialConnectionID,
                clientPid: Int(getpid()), sessionKey: sessionKey
            )
            XCTAssertEqual(initial.outcome, "applied")
            XCTAssertEqual(window.mcpServer.runRouteBindings.connectionID(forRunID: runID), initialConnectionID)
            let pending = await manager.debugPendingPolicySnapshot(for: clientName)
            XCTAssertTrue(pending.isEmpty, "The initial one-shot policy must be consumed")

            // A different token with identical ancestry is not authority to take over the run.
            let second = await manager.debugApplyPendingPolicy(
                clientName: clientName, connectionID: secondConnectionID,
                clientPid: Int(getpid()), sessionKey: "second-\(sessionKey)"
            )
            XCTAssertEqual(second.outcome, "fallback")
            let secondRunID = await manager.debugCachedRunID(for: secondConnectionID)
            XCTAssertNil(secondRunID)
            XCTAssertNil(second.windowID)
            XCTAssertEqual(second.purpose, .unknown)
            XCTAssertTrue(second.restrictedTools.isEmpty)
            XCTAssertNil(window.mcpServer.runRouteBindings.connectionIDToRunID[secondConnectionID])
            XCTAssertEqual(window.mcpServer.runRouteBindings.connectionID(forRunID: runID), initialConnectionID)

            // The original capability token still authorizes a reconnect handover.
            let reconnect = await manager.debugApplyPendingPolicy(
                clientName: clientName, connectionID: reconnectConnectionID,
                clientPid: Int(getpid()), sessionKey: sessionKey
            )
            let reconnectRunID = await manager.debugCachedRunID(for: reconnectConnectionID)
            XCTAssertEqual(reconnectRunID, runID)
            XCTAssertEqual(reconnect.windowID, window.windowID)
            XCTAssertEqual(reconnect.purpose, .agentModeRun)
            XCTAssertEqual(reconnect.restrictedTools, restrictedTools)
            XCTAssertEqual(window.mcpServer.runRouteBindings.connectionID(forRunID: runID), reconnectConnectionID)

            // An explicit new run-owned policy authorizes the second token too.
            await installPolicy()
            let explicit = await manager.debugApplyPendingPolicy(
                clientName: clientName, connectionID: secondConnectionID,
                clientPid: Int(getpid()), sessionKey: "second-\(sessionKey)"
            )
            XCTAssertEqual(explicit.outcome, "applied")
            let explicitRunID = await manager.debugCachedRunID(for: secondConnectionID)
            XCTAssertEqual(explicitRunID, runID)
            XCTAssertEqual(explicit.purpose, .agentModeRun)
            XCTAssertEqual(explicit.restrictedTools, restrictedTools)
            XCTAssertEqual(window.mcpServer.runRouteBindings.connectionID(forRunID: runID), secondConnectionID)
        }

        @MainActor
        func testSharedProviderProcessUsesExactRunAffinityAndRejectsAmbiguousBootstrap() async {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            WindowStatesManager.shared.registerWindowState(window)
            let client = AgentProviderKind.openCodeMCPClientID
            let runA = UUID(), runB = UUID()
            let firstA = UUID(), firstB = UUID(), unknown = UUID(), reconnectB = UUID(), reconnectAgain = UUID()
            let tokenA = "shared-process-A-\(runA)", tokenB = "shared-process-B-\(runB)"
            addTeardownBlock { @MainActor in
                for runID in [runA, runB] {
                    await manager.clearExpectedAgentPID(getppid(), for: client, runID: runID)
                    await manager.clearExpectedAgentPID(getpid(), for: client, runID: runID)
                    await manager.clearClientConnectionPolicy(for: client, windowID: window.windowID, runID: runID)
                    await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
                }
                for id in [firstA, firstB, unknown, reconnectB, reconnectAgain] {
                    await manager.removeConnection(id)
                }
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            func install(_ runID: UUID, expectedPID: pid_t = getppid()) async {
                await manager.registerExpectedAgentPID(expectedPID, for: client, runID: runID)
                await manager.installClientConnectionPolicy(
                    for: client, windowID: window.windowID, restrictedTools: ["apply_edits"],
                    oneShot: true, reason: "Shared-process exact run regression", ttl: 60,
                    runID: runID, purpose: .agentModeRun, requiresExpectedAgentPID: true
                )
            }
            // Establish each route unambiguously, then reuse the same provider process
            // for both. Their tokens, not ancestry or queue order, identify reconnects.
            for (run, connection, token) in [(runA, firstA, tokenA), (runB, firstB, tokenB)] {
                let pid = run == runA ? getpid() : getppid()
                await install(run, expectedPID: pid)
                let admitted = await manager.debugApplyPendingPolicy(
                    clientName: client, connectionID: connection, clientPid: Int(pid), sessionKey: token
                )
                XCTAssertEqual(admitted.outcome, "applied")
                XCTAssertEqual(admitted.runID, run)
            }
            await install(runA)
            await install(runB)
            let ambiguous = await manager.debugApplyPendingPolicy(
                clientName: client, connectionID: unknown, clientPid: Int(getpid()), sessionKey: "unknown-\(UUID())"
            )
            XCTAssertEqual(ambiguous.outcome, "rejected:ambiguous_run_policy")
            let unknownRun = await manager.debugCachedRunID(for: unknown)
            XCTAssertNil(unknownRun)
            let unconsumed = await manager.debugPendingPolicySnapshot(for: client)
            XCTAssertEqual(Set(unconsumed.compactMap(\.runID)), [runA, runB])

            let reconnected = await manager.debugApplyPendingPolicy(
                clientName: client, connectionID: reconnectB, clientPid: Int(getpid()), sessionKey: tokenB
            )
            XCTAssertEqual(reconnected.outcome, "applied")
            XCTAssertEqual(reconnected.runID, runB, "Older A must not capture or deny B's reconnect")
            XCTAssertEqual(window.mcpServer.runRouteBindings.connectionID(forRunID: runA), firstA)
            XCTAssertEqual(window.mcpServer.runRouteBindings.connectionID(forRunID: runB), reconnectB)
            let remaining = await manager.debugPendingPolicySnapshot(for: client)
            XCTAssertEqual(remaining.compactMap(\.runID), [runA])

            // Even without another B policy, the authenticated B token can reconnect
            // while A is pending. It must neither consume A nor fall back to its window/run.
            let again = await manager.debugApplyPendingPolicy(
                clientName: client, connectionID: reconnectAgain, clientPid: Int(getpid()), sessionKey: tokenB
            )
            XCTAssertEqual(again.outcome, "fallback")
            let againRun = await manager.debugCachedRunID(for: reconnectAgain)
            XCTAssertEqual(againRun, runB)
            XCTAssertEqual(window.mcpServer.runRouteBindings.connectionID(forRunID: runA), firstA)

            // A sole pending B policy is still ambiguous for a fresh token whose PID
            // also owns active A. Dropping a reconnect token must never capture B.
            await manager.clearClientConnectionPolicy(for: client, windowID: window.windowID, runID: runA)
            await install(runB)
            let lonePending = await manager.debugApplyPendingPolicy(
                clientName: client, connectionID: unknown, clientPid: Int(getpid()), sessionKey: "fresh-\(UUID())"
            )
            XCTAssertEqual(lonePending.outcome, "rejected:ambiguous_run_policy")
            let stillPending = await manager.debugPendingPolicySnapshot(for: client)
            XCTAssertEqual(stillPending.compactMap(\.runID), [runB])
        }

        @MainActor
        func testTerminalRunCleanupRetiresOnlyItsPendingBootstrapPolicy() async {
            let manager = ServerNetworkManager(domainHost: AppDomainRuntimeComposition.shared.runtime.domainHost)
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            WindowStatesManager.shared.registerWindowState(window)
            let client = AgentProviderKind.openCodeMCPClientID
            let retired = UUID(), next = UUID(), connection = UUID()
            addTeardownBlock { @MainActor in
                for runID in [retired, next] {
                    await manager.clearExpectedAgentPID(getpid(), for: client, runID: runID)
                    await manager.cleanupRunRoutingState(for: runID, windowID: window.windowID)
                }
                await manager.removeConnection(connection)
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            for runID in [retired, next] {
                await manager.registerExpectedAgentPID(getpid(), for: client, runID: runID)
                await manager.installClientConnectionPolicy(
                    for: client, windowID: window.windowID, restrictedTools: ["apply_edits"],
                    oneShot: true, ttl: 60, runID: runID, purpose: .agentModeRun,
                    requiresExpectedAgentPID: true
                )
            }
            // The route owner can finish before its socket arrives. Normal run cleanup,
            // not fixture-wide policy clearing, must fence that late bootstrap.
            await manager.cleanupRunRoutingState(for: retired, windowID: window.windowID)
            let policies = await manager.debugPendingPolicySnapshot(for: client)
            XCTAssertEqual(policies.compactMap(\.runID), [next])
            let admitted = await manager.debugApplyPendingPolicy(
                clientName: client, connectionID: connection, clientPid: Int(getpid()),
                sessionKey: "after-terminal-\(UUID())"
            )
            XCTAssertEqual(admitted.outcome, "applied")
            XCTAssertEqual(admitted.runID, next)
            XCTAssertNil(window.mcpServer.runRouteBindings.connectionID(forRunID: retired))
        }

        func testCachedWindowDoesNotBreakDuplicateStableAffinityTie() async {
            let manager = ServerNetworkManager()
            let workspaceID = UUID()
            let record = routingRecord(clientName: "duplicate", sessionKey: "key", windowID: 1, workspaceID: workspaceID, instanceNumber: 2)
            await manager.debugInstallPersistedRoutingFixtureForTesting(records: [record], cachedWindowIDs: ["key": 1])
            await manager.debugSetRoutingWindowSnapshotForTesting([1, 2].map {
                MCPRoutingWindowSnapshot(workspaceID: workspaceID, instanceNumber: 2, windowID: $0)
            })
            let preferred = await manager.debugPreferredWindowIDForTesting(clientName: "duplicate", sessionKey: "key")
            XCTAssertNil(preferred)
        }

        @MainActor
        func testPreCallBindingRejectsUnrelatedWindowThenRestoresStableWorkspace() async throws {
            let clientName = "Issue862RoutingBoundaryTests"
            let sessionKey = "issue-862-boundary-\(UUID().uuidString)"
            let workspaceA = workspace(name: "Restored A", root: "/tmp/issue-862-a")
            let workspaceB = workspace(name: "Unrelated B", root: "/tmp/issue-862-b")
            let manager = ServerNetworkManager.shared
            let previousWindows = WindowStatesManager.shared.allWindows
            // Register first so XCTest runs this final restoration after the connection
            // and each owned window have finished teardown while routing persistence is suppressed.
            addTeardownBlock { @MainActor in
                await manager.debugRestorePersistedRoutingFixtureForTesting()
                WindowStatesManager.shared.allWindows = previousWindows
            }
            // Snapshot and suppress shared routing persistence before any window setup can mutate it.
            await manager.debugInstallPersistedRoutingFixtureForTesting(records: [])
            WindowStatesManager.shared.allWindows = []
            let liveB = try await makeWindow(activeWorkspace: workspaceB)
            addTeardownBlock { @MainActor in
                _ = await liveB.mcpServer.setWindowToolsEnabled(false)
                WindowStatesManager.shared.allWindows.removeAll { $0 === liveB }
                WindowStatesManager.shared.clearInstanceAssignment(forWindowID: liveB.windowID)
                if !liveB.isClosing {
                    await liveB.tearDown()
                }
            }
            let restoredA = try await makeWindow(activeWorkspace: workspaceA)
            addTeardownBlock { @MainActor in
                _ = await restoredA.mcpServer.setWindowToolsEnabled(false)
                WindowStatesManager.shared.allWindows.removeAll { $0 === restoredA }
                WindowStatesManager.shared.clearInstanceAssignment(forWindowID: restoredA.windowID)
                if !restoredA.isClosing {
                    await restoredA.tearDown()
                }
            }
            WindowStatesManager.shared.allWindows = [liveB]
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let liveBToolsEnabled = await liveB.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(liveBToolsEnabled)

            let persistedWorkspaceInstanceNumber = 1
            let record = routingRecord(
                clientName: clientName,
                sessionKey: sessionKey,
                windowID: liveB.windowID,
                workspaceID: workspaceA.id,
                instanceNumber: persistedWorkspaceInstanceNumber
            )
            await manager.debugInstallPersistedRoutingFixtureForTesting(
                records: [record],
                cachedWindowIDs: [sessionKey: liveB.windowID]
            )
            let liveBInstanceNumber = try XCTUnwrap(
                WindowStatesManager.shared.recordWorkspaceSwitch(
                    forWindowID: liveB.windowID,
                    to: workspaceB
                )
            )
            liveB.setWorkspaceInstanceAssignment(
                WorkspaceInstanceAssignment(workspaceID: workspaceB.id, number: liveBInstanceNumber)
            )
            await manager.debugSetRoutingWindowSnapshotForTesting([
                MCPRoutingWindowSnapshot(
                    workspaceID: workspaceB.id,
                    instanceNumber: liveBInstanceNumber,
                    windowID: liveB.windowID
                )
            ])

            let connection = try await makeProductionMCPConnection(
                networkManager: manager,
                clientName: clientName,
                sessionToken: sessionKey
            )
            addTeardownBlock { await connection.cleanup() }

            // Exercise the ordinary pre-call binding boundary before the tool decision.
            _ = try await connection.client.listTools()
            let selectedAfterPreCallBinding = await manager.selectedWindow(for: connection.connectionID)
            XCTAssertNil(selectedAfterPreCallBinding)
            XCTAssertNil(liveB.mcpServer.connectionBindingSnapshot(route: liveB.mcpServer.routeResources, forConnection: connection.connectionID).windowID)

            let rejected = try await connection.client.callTool(
                name: "get_file_tree",
                arguments: ["type": .string("roots"), "_rawJSON": .bool(true)]
            )
            XCTAssertEqual(rejected.isError, true, toolText(rejected))
            XCTAssertTrue(toolText(rejected).contains("workspace routing affinity"), toolText(rejected))
            let selectedAfterRejectedCall = await manager.selectedWindow(for: connection.connectionID)
            XCTAssertNil(selectedAfterRejectedCall)
            let recordsBeforeRestore = await manager.debugRoutingRecordsForTesting(clientName: clientName)
            let retainedBeforeRestore = try XCTUnwrap(recordsBeforeRestore.first)
            XCTAssertEqual(retainedBeforeRestore.lastWorkspaceID, workspaceA.id)
            XCTAssertEqual(
                retainedBeforeRestore.lastWorkspaceInstanceNumber,
                persistedWorkspaceInstanceNumber
            )
            XCTAssertNil(retainedBeforeRestore.lastWindowID)

            // Restore A through the same instance-number authority that production uses.
            // The allWindows list and enabled catalog provide the real live dispatch target
            // without registering a persistent window-session fixture.
            _ = await liveB.mcpServer.setWindowToolsEnabled(false)
            WindowStatesManager.shared.allWindows = []
            WindowStatesManager.shared.clearInstanceAssignment(forWindowID: liveB.windowID)
            liveB.beginClose()
            await liveB.tearDown()
            let restoredAInstanceNumber = try XCTUnwrap(
                WindowStatesManager.shared.recordWorkspaceSwitch(
                    forWindowID: restoredA.windowID,
                    to: workspaceA
                )
            )
            restoredA.setWorkspaceInstanceAssignment(
                WorkspaceInstanceAssignment(workspaceID: workspaceA.id, number: restoredAInstanceNumber)
            )
            XCTAssertEqual(restoredAInstanceNumber, persistedWorkspaceInstanceNumber)
            let restoredAToolsEnabled = await restoredA.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(restoredAToolsEnabled)

            // A is restored under a different numeric ID; the same real tool call now
            // reaches that window rather than falling back to B. File tools still require
            // a bound tab context, which this routing-only fixture does not create.
            WindowStatesManager.shared.allWindows = [restoredA]
            await manager.debugSetRoutingWindowSnapshotForTesting([
                MCPRoutingWindowSnapshot(
                    workspaceID: workspaceA.id,
                    instanceNumber: restoredAInstanceNumber,
                    windowID: restoredA.windowID
                )
            ])
            let restored = try await connection.client.callTool(
                name: "get_file_tree",
                arguments: ["type": .string("roots"), "_rawJSON": .bool(true)]
            )
            XCTAssertEqual(restored.isError, true)
            XCTAssertTrue(toolText(restored).contains("No tab context is bound for get_file_tree"))
            let selectedAfterRestore = await manager.selectedWindow(for: connection.connectionID)
            XCTAssertEqual(selectedAfterRestore, restoredA.windowID)
            let recordsAfterRestore = await manager.debugRoutingRecordsForTesting(clientName: clientName)
            let retainedAfterRestore = try XCTUnwrap(recordsAfterRestore.first)
            XCTAssertEqual(retainedAfterRestore.lastWorkspaceID, workspaceA.id)
            XCTAssertEqual(
                retainedAfterRestore.lastWorkspaceInstanceNumber,
                restoredAInstanceNumber
            )
        }

        /// Choosing a window reads only the published list, so a busy main thread can't delay the answer.
        @MainActor
        func testUnknownWindowIsRefusedWhileMainThreadIsBlocked() async throws {
            let window = try await makeSoleRoutableWindow()
            let connection = try await makeProductionMCPConnection(
                networkManager: .shared, clientName: "BlockedMainRefusal", sessionToken: UUID().uuidString
            )
            addTeardownBlock { await connection.cleanup() }
            let missing = window.windowID + 1_000_000
            let client = connection.client

            let answer = try answerWhileMainThreadIsBlocked {
                try await client.callTool(name: "get_file_tree", arguments: ["_windowID": .int(missing)]).isError
            }

            XCTAssertEqual(answer, true)
            let selected = await ServerNetworkManager.shared.selectedWindow(for: connection.connectionID)
            XCTAssertNil(selected)
        }

        @MainActor
        func testWindowToolCallIsAnsweredWhileMainThreadIsBlocked() async throws {
            let window = try await makeSoleRoutableWindow()
            let manager = ServerNetworkManager.shared
            let connection = try await makeProductionMCPConnection(
                networkManager: manager, clientName: "BlockedMainCall", sessionToken: UUID().uuidString
            )
            addTeardownBlock { await connection.cleanup() }
            await manager.debugSetResolvedToolOperationOverride(toolName: "get_file_tree") { .string("answered") }
            addTeardownBlock { await manager.debugSetResolvedToolOperationOverride(toolName: "get_file_tree", operation: nil) }
            let client = connection.client
            let runID = UUID(), runConnectionID = UUID()
            XCTAssertEqual(
                window.mcpServer.runRouteBindings.register(connectionID: runConnectionID, runID: runID, windowID: window.windowID),
                .registered(displacedConnectionID: nil)
            )

            let answer = try answerWhileMainThreadIsBlocked {
                try await (client.callTool(name: "get_file_tree", arguments: [:]), manager.runIDForConnection(runConnectionID))
            }

            let (result, mappedRunID) = try XCTUnwrap(answer)
            XCTAssertNotEqual(result.isError, true)
            XCTAssertTrue(toolText(result).contains("answered"))
            XCTAssertEqual(mappedRunID, runID)
            let selected = await manager.selectedWindow(for: connection.connectionID)
            XCTAssertEqual(selected, window.windowID)
        }

        /// Runs the real tools, so the answers must match what the window shows.
        @MainActor
        func testBindingAndTabsAreListedWhileMainThreadIsBlocked() async throws {
            let settings = GlobalSettingsStore.shared
            let hadPresence = settings.optionalFeatures().isOn(.operatorPresence)
            settings.setFeatures([.operatorPresence: true])
            defer { settings.setFeatures([.operatorPresence: hadPresence]) }
            let window = try await makeSoleRoutableWindow()
            let connection = try await makeProductionMCPConnection(
                networkManager: .shared, clientName: "BlockedMainList", sessionToken: UUID().uuidString
            )
            addTeardownBlock { await connection.cleanup() }
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let tabID = try XCTUnwrap(workspace.activeComposeTabID ?? workspace.composeTabs.first?.id)
            try window.mcpServer.bindTabForConnection(
                route: window.mcpServer.routeResources, connectionID: connection.connectionID, clientName: "BlockedMainList",
                tabID: tabID, workspaceID: workspace.id, windowID: window.windowID
            )
            let client = connection.client

            let answer = try answerWhileMainThreadIsBlocked {
                try await (
                    client.callTool(name: "bind_context", arguments: ["op": .string("list"), "_rawJSON": .bool(true)]),
                    client.callTool(name: "manage_workspaces", arguments: ["action": .string("list_tabs"), "_rawJSON": .bool(true)])
                )
            }

            let (listed, tabs) = try XCTUnwrap(answer)
            XCTAssertNotEqual(listed.isError, true, toolText(listed))
            let response = try JSONDecoder().decode(BindContextResponse.self, from: Data(toolText(listed).utf8))
            XCTAssertEqual(response.binding.contextID, tabID)
            XCTAssertTrue(response.binding.explicit)
            XCTAssertEqual(response.windows?.map(\.windowID), [window.windowID])
            XCTAssertEqual(response.windows?.first?.tabs.filter(\.isBound).map(\.contextID), [tabID])
            XCTAssertNotEqual(tabs.isError, true, toolText(tabs))
            XCTAssertTrue(toolText(tabs).contains(tabID.uuidString), toolText(tabs))
        }

        @MainActor
        func testClosingAWindowEndsOnlyItsOwnCalls() async throws {
            let closing = try await makeSoleRoutableWindow()
            let staying = try await makeWindow(activeWorkspace: workspace(name: "Staying", root: "/tmp/routing-staying"))
            addTeardownBlock { @MainActor in
                _ = await staying.mcpServer.setWindowToolsEnabled(false)
                await staying.tearDown()
            }
            WindowStatesManager.shared.allWindows = [closing, staying]
            let enabled = await staying.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)
            let manager = ServerNetworkManager.shared
            func call(in window: WindowState) async throws -> ServerNetworkManager.WindowToolDispatchIdentity {
                let handle = try XCTUnwrap(window.mcpServer.routeResources.catalogHandle)
                let identity = await manager.captureWindowToolDispatchIdentity(
                    windowID: window.windowID, catalogRegistrationHandle: handle
                )
                return try XCTUnwrap(identity)
            }
            let ended = try await call(in: closing)
            let kept = try await call(in: staying)

            closing.beginClose()

            let endedIsCurrent = await manager.isCurrentWindowToolDispatchIdentity(ended)
            XCTAssertFalse(endedIsCurrent)
            let keptIsCurrent = await manager.isCurrentWindowToolDispatchIdentity(kept)
            XCTAssertTrue(keptIsCurrent)
        }

        @MainActor
        func testAutomaticMappingIsSavedOnlyWhileItsWindowIsStillTheOnlyOpenOne() async throws {
            let window = try await makeSoleRoutableWindow()
            let other = try await makeWindow(activeWorkspace: workspace(name: "Other", root: "/tmp/routing-other"))
            addTeardownBlock { @MainActor in await other.tearDown() }
            let manager = ServerNetworkManager.shared
            let connection = try await makeProductionMCPConnection(
                networkManager: manager, clientName: "AutomaticMapping", sessionToken: UUID().uuidString
            )
            addTeardownBlock { await connection.cleanup() }
            func assertRefused(_ message: String) async {
                let saved = await manager.setAutomaticConnectionWindowMapping(connection.connectionID, windowID: window.windowID)
                XCTAssertFalse(saved, message)
                let selected = await manager.selectedWindow(for: connection.connectionID)
                XCTAssertNil(selected, message)
            }

            WindowStatesManager.shared.allWindows = [window, other]
            await assertRefused("a second window opened after the choice")
            WindowStatesManager.shared.allWindows = [other]
            await assertRefused("the chosen window was replaced")
            WindowStatesManager.shared.allWindows = [window]
            window.beginClose()
            await assertRefused("the chosen window started closing")
        }

        @MainActor
        func testClosingWindowListedFirstDoesNotHideTheOpenOne() async throws {
            let closing = try await makeSoleRoutableWindow()
            let open = try await makeWindow(activeWorkspace: workspace(name: "Open", root: "/tmp/routing-open"))
            addTeardownBlock { @MainActor in
                _ = await open.mcpServer.setWindowToolsEnabled(false)
                await open.tearDown()
            }
            WindowStatesManager.shared.allWindows = [closing, open]
            let enabled = await open.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)

            closing.beginClose()

            let inventory = MCPRoutingInventory.shared.snapshot
            XCTAssertEqual(inventory.windows.first?.windowID, closing.windowID)
            XCTAssertEqual(inventory.windows.first?.toolsEnabled, true)
            XCTAssertTrue(inventory.hasSoleScene)
            XCTAssertEqual(inventory.openToolWindow?.windowID, open.windowID)
        }

        /// Without a tab a tool works on whatever the window shows, so a switch before it starts must stop it.
        @MainActor
        func testCallWithoutATabDoesNotStartAfterItsWindowSwitchedWorkspace() async throws {
            let window = try await makeSoleRoutableWindow()
            let manager = ServerNetworkManager.shared
            let handle = try XCTUnwrap(window.mcpServer.routeResources.catalogHandle)
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let tabID = try XCTUnwrap(workspace.activeComposeTabID ?? workspace.composeTabs.first?.id)
            let withoutTab = UUID(), withTab = UUID()
            try window.mcpServer.bindTabForConnection(
                route: window.mcpServer.routeResources, connectionID: withTab, clientName: "WithTab",
                tabID: tabID, workspaceID: workspace.id, windowID: window.windowID
            )
            func route(_ connectionID: UUID) async throws -> ServerNetworkManager.WindowToolDispatchIdentity {
                let workspaceID = await manager.visibleWorkspaceUsed(
                    byConnection: connectionID, windowID: window.windowID, hasTabHint: false
                )
                let identity = await manager.captureWindowToolDispatchIdentity(
                    windowID: window.windowID, catalogRegistrationHandle: handle, workspaceID: workspaceID
                )
                return try XCTUnwrap(identity)
            }
            func starts(_ connectionID: UUID, _ identity: ServerNetworkManager.WindowToolDispatchIdentity) async -> Bool {
                await (try? manager.withWindowToolOwnership(
                    windowID: window.windowID, connectionID: connectionID, toolName: "git",
                    windowIdentity: identity, recordScope: false
                ) { true }) ?? false
            }
            let unbound = try await route(withoutTab), bound = try await route(withTab)
            let startsBefore = await starts(withoutTab, unbound)
            XCTAssertTrue(startsBefore)

            window.workspaceManager.setActiveWorkspaceID(nil)

            let unboundStarts = await starts(withoutTab, unbound)
            XCTAssertFalse(unboundStarts)
            let boundStarts = await starts(withTab, bound)
            XCTAssertTrue(boundStarts, "a bound tab decides the workspace, whatever the window shows")
            let unboundIsCurrent = await manager.isCurrentWindowToolDispatchIdentity(unbound)
            XCTAssertTrue(unboundIsCurrent, "a call that already started keeps its result")
        }

        /// An owned run read while the main thread ends it is either whole or gone, never unowned.
        @MainActor
        func testRunEndingDuringALookupIsNeverReturnedWithoutItsOwner() async {
            let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
            let bindings = route.runRouteBindings
            let connectionID = UUID()
            let finished = OSAllocatedUnfairLock(initialState: false)
            let reader = Task.detached {
                var unowned = 0
                while !finished.withLock({ $0 }) {
                    if let run = bindings.currentRun(for: connectionID), run.ownership == nil { unowned += 1 }
                }
                return unowned
            }
            for _ in 0 ..< 5000 {
                let receipt = MCPRunRoutingCleanupReceipt(
                    managerIdentity: ObjectIdentifier(route), policyID: UUID(), runID: UUID(), routeID: route.identity.routeID,
                    routingAuthorityGeneration: 1, routingWaitGeneration: nil, routeOwner: route
                )
                _ = bindings.register(
                    connectionID: connectionID, runID: receipt.runID, windowID: receipt.routeID, cleanupReceipt: receipt
                )
                XCTAssertEqual(bindings.currentRun(for: connectionID)?.runID, receipt.runID)
                bindings.consumeCleanup(receipt)
                XCTAssertNil(bindings.currentRun(for: connectionID))
            }
            finished.withLock { $0 = true }
            let unowned = await reader.value
            XCTAssertEqual(unowned, 0)
        }

        @MainActor
        func testPublishedRoutingFollowsWindowChangesInTheSameTurn() async throws {
            let window = try await makeSoleRoutableWindow()
            func published() -> MCPRoutingInventory.Window? {
                MCPRoutingInventory.shared.snapshot.window(withID: window.windowID)
            }
            XCTAssertEqual(published()?.windowIdentity, ObjectIdentifier(window))
            XCTAssertEqual(published()?.workspaceID, window.workspaceManager.activeWorkspaceID)
            XCTAssertTrue(MCPRoutingInventory.shared.snapshot.hasSoleScene)

            window.mcpServer.updateWindowToolsEnabled(false)
            XCTAssertEqual(published()?.toolsEnabled, false)
            window.mcpServer.updateWindowToolsEnabled(true)
            XCTAssertEqual(published()?.toolsEnabled, true)
            window.isCurrentlyFocused.toggle()
            XCTAssertEqual(published()?.isFocused, window.isCurrentlyFocused)

            let entry = WindowSessionEntry(
                windowKind: .standard, workspaceID: UUID(), workspaceName: "Saved",
                isEphemeral: false, primaryRepoPath: nil, lastFocused: false,
                workspaceInstanceNumber: 1, mcpToolsEnabled: true, isMiniaturized: false
            )
            _ = window.restoreLifetime.accept(entry, completion: nil)
            XCTAssertFalse(MCPRoutingInventory.shared.snapshot.isComplete)
            _ = window.restoreLifetime.retirePending()
            XCTAssertTrue(MCPRoutingInventory.shared.snapshot.isComplete)

            window.workspaceManager.setActiveWorkspaceID(nil)
            XCTAssertNil(try XCTUnwrap(published()).workspaceID)

            window.beginClose()
            XCTAssertEqual(published()?.isClosing, true)
            XCTAssertEqual(MCPRoutingInventory.shared.snapshot.sceneCount, 0)
        }

        /// Off-main readers see each step, so handing a saved entry to its window must not look finished between two.
        @MainActor
        func testHandingASavedEntryToItsWindowNeverLooksFinished() {
            let owner = WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
            let coordinator = owner.restoreCoordinator
            var entry = WindowSessionEntry(
                windowKind: .standard, workspaceID: UUID(), workspaceName: "Saved",
                isEphemeral: false, primaryRepoPath: nil, lastFocused: false,
                workspaceInstanceNumber: 1, mcpToolsEnabled: true, isMiniaturized: false
            )
            entry.sceneID = UUID()
            coordinator.beginLoading(awaitNativeRestoration: true)
            defer { coordinator.cancelForTermination() }
            coordinator.finishLoading(entries: [entry])
            coordinator.applyEntry = { _, _, _, _ in }
            var steps: [Bool] = []
            coordinator.onDispatchStateChange = { steps.append(coordinator.persistenceGate.isRestoreInProgress) }

            XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: .nativeRestored, sceneID: entry.sceneID))

            XCTAssertEqual(coordinator.persistenceGate.restoringWindowIDs, [1])
            XCTAssertGreaterThan(steps.count, 1)
            XCTAssertFalse(steps.contains(false))
        }

        // MARK: - What the routing file keeps

        /// Every one-off command used to leave a record in the file for a day, and each write covers the
        /// whole file. The file must not be written at all while commands come and go.
        func testOneOffCommandsNeverWriteTheRoutingFileAndLeaveNoRecord() async throws {
            let file = try installRoutingFile(records: [bridgeKey: [bridgeRecord(sessionKey: "bridge-token")]])
            let manager = ServerNetworkManager()
            let before = try routingFileStamp(file)

            for _ in 0 ..< 50 {
                let connection = try await makeProductionMCPConnection(
                    networkManager: manager, clientName: execName, sessionToken: UUID().uuidString
                )
                await manager.setConnectionWindowMapping(connection.connectionID, windowID: 17, schedulePersistence: false)
                await manager.updateRoutingRecordForConnection(connection.connectionID, clientID: execName)
                let whileConnected = await manager.debugRoutingRecordsForTesting(clientName: execKey)
                XCTAssertEqual(whileConnected.map(\.lastConnectionUUID), [connection.connectionID])
                await manager.debugRemoveConnection(connection.connectionID)
                let afterClosing = await manager.debugRoutingRecordsForTesting(clientName: execKey)
                XCTAssertTrue(afterClosing.isEmpty, "Closing the connection must remove its record")
                await connection.cleanup()
            }

            XCTAssertEqual(try routingFileStamp(file), before, "One-off commands must not write the file")
        }

        func testBridgeClientRecordIsSavedAndRestoredWhileACommandIsConnected() async throws {
            _ = try installRoutingFile(records: [:])
            let manager = ServerNetworkManager()
            let sessionKey = UUID().uuidString
            let command = try await makeProductionMCPConnection(
                networkManager: manager, clientName: execName, sessionToken: UUID().uuidString
            )
            await manager.updateRoutingRecordForConnection(command.connectionID, clientID: execName)
            let bridge = try await makeProductionMCPConnection(
                networkManager: manager, clientName: bridgeKey, sessionToken: sessionKey
            )
            await manager.updateRoutingRecordForConnection(bridge.connectionID, clientID: bridgeKey)

            XCTAssertEqual(Set(MCPRoutingStateStore.load().records.keys), [bridgeKey])
            await bridge.cleanup()
            await command.cleanup()

            let restarted = ServerNetworkManager()
            let restored = await restarted.debugRoutingRecordsForTesting(clientName: bridgeKey)
            XCTAssertEqual(restored.map(\.sessionKey), [sessionKey])
        }

        /// The new connection is still without a window here, so the record names the old one.
        func testRetriedCommandIsStillRefusedWhenItsOldConnectionClosesFirst() async throws {
            try await checkRecordLastsUntilBothConnectionsClose(newerHasWindow: false, closingNewerFirst: false)
        }

        func testClosingAReplacedCommandConnectionKeepsTheNewerRecord() async throws {
            try await checkRecordLastsUntilBothConnectionsClose(newerHasWindow: true, closingNewerFirst: false)
        }

        func testCommandIsStillRefusedWhenANewerConnectionWithItsTokenCloses() async throws {
            try await checkRecordLastsUntilBothConnectionsClose(newerHasWindow: true, closingNewerFirst: true)
        }

        /// A command that retries its first connection keeps its token, so both connections share one record.
        /// It must keep refusing other windows for the connection that is left, and go with the last one.
        private func checkRecordLastsUntilBothConnectionsClose(newerHasWindow: Bool, closingNewerFirst: Bool) async throws {
            _ = try installRoutingFile(records: [:])
            let manager = ServerNetworkManager()
            let token = UUID().uuidString
            var connections: [Issue862ProductionMCPConnection] = []
            for hasWindow in [true, newerHasWindow] {
                let connection = try await makeProductionMCPConnection(
                    networkManager: manager, clientName: execName, sessionToken: token
                )
                connections.append(connection)
                guard hasWindow else { continue }
                // No open window has this ID, as when the command's window has closed.
                await manager.setConnectionWindowMapping(connection.connectionID, windowID: 17, schedulePersistence: false)
                await manager.updateRoutingRecordForConnection(connection.connectionID, clientID: execName)
            }
            let closingOrder = closingNewerFirst ? connections.reversed() : connections

            await manager.debugRemoveConnection(closingOrder[0].connectionID)
            let resolution = await manager.persistedRoutingResolution(for: closingOrder[1].connectionID)
            guard case .unresolved = resolution else {
                return XCTFail("The command must be refused, not sent to another window: \(resolution)")
            }

            await manager.debugRemoveConnection(closingOrder[1].connectionID)
            let remaining = await manager.debugRoutingRecordsForTesting(clientName: execKey)
            XCTAssertTrue(remaining.isEmpty)
            for connection in connections.reversed() {
                await connection.cleanup()
            }
        }

        /// The window is remembered at once and the record follows, so a command can close in between.
        func testCommandThatClosesBeforeItsRecordIsMadeLeavesNoWindowBehind() async throws {
            _ = try installRoutingFile(records: [:])
            let manager = ServerNetworkManager()
            let connection = try await makeProductionMCPConnection(
                networkManager: manager, clientName: execName, sessionToken: UUID().uuidString
            )
            await manager.setConnectionWindowMapping(connection.connectionID, windowID: 17, schedulePersistence: false)
            let whileConnected = await manager.lastWindowByClientSession[execKey]
            XCTAssertEqual(whileConnected?.count, 1)

            await manager.debugRemoveConnection(connection.connectionID)
            let afterClosing = await manager.lastWindowByClientSession[execKey]
            XCTAssertNil(afterClosing)
            await connection.cleanup()
        }

        /// The record of a connected command is what stops the app from guessing another window.
        /// The app registers the connection, assigns the window and writes the record here, so a record
        /// that is skipped because the connection is not registered yet fails this test.
        @MainActor
        func testCommandWhoseWindowClosedIsRefusedWhileOneOtherWindowIsOpen() async throws {
            let closing = try await makeSoleRoutableWindow()
            let staying = try await makeWindow(activeWorkspace: workspace(name: "Staying", root: "/tmp/routing-exec-staying"))
            addTeardownBlock { @MainActor in
                _ = await staying.mcpServer.setWindowToolsEnabled(false)
                await staying.tearDown()
            }
            WindowStatesManager.shared.allWindows = [closing, staying]
            let enabled = await staying.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)
            let manager = ServerNetworkManager.shared
            // Creating the first window makes the app install its handler in a task of its own. Waiting for it
            // keeps it from replacing the test's handler, and gives the teardown the right one to put back.
            let appHandler = try await waitFor { await manager.connectionApprovalHandler }
            addTeardownBlock { await manager.setConnectionApprovalHandler(appHandler) }
            // Stands in for the user's approval only.
            await manager.setConnectionApprovalHandler { id, client in
                await manager.tryReserveConnectionSlot(connectionID: id, clientID: client.name)
            }
            let connection = try await makeProductionMCPConnection(
                networkManager: manager, clientName: execName, sessionToken: UUID().uuidString,
                registeringLikeTheApp: true
            )
            addTeardownBlock {
                await connection.cleanup()
                let isRunning = await manager.isRunning()
                XCTAssertEqual(isRunning, connection.wasNetworkManagerRunning, "Later tests share this manager")
            }

            _ = try await connection.client.callTool(
                name: "get_file_tree",
                arguments: ["type": .string("roots"), "_windowID": .int(closing.windowID)]
            )
            let assigned = await manager.selectedWindow(for: connection.connectionID)
            XCTAssertEqual(assigned, closing.windowID)
            // The app writes the record in a task of its own right after it assigns the window.
            let key = execKey
            let record = try await waitFor { await manager.debugRoutingRecordsForTesting(clientName: key).first }
            XCTAssertEqual(record.lastConnectionUUID, connection.connectionID)
            XCTAssertEqual(record.lastWorkspaceID, closing.workspaceManager.activeWorkspace?.id)

            closing.beginClose()
            WindowStatesManager.shared.allWindows = [staying]
            await manager.clearWindowSelectionIfClosed(closing.windowID)
            XCTAssertEqual(MCPRoutingInventory.shared.snapshot.openToolWindow?.windowID, staying.windowID)

            let rejected = try await connection.client.callTool(
                name: "get_file_tree",
                arguments: ["type": .string("roots"), "_rawJSON": .bool(true)]
            )
            XCTAssertEqual(rejected.isError, true, toolText(rejected))
            XCTAssertTrue(toolText(rejected).contains("workspace routing affinity"), toolText(rejected))
            let selected = await manager.selectedWindow(for: connection.connectionID)
            XCTAssertNil(selected)
        }

        /// Files written by earlier builds hold command records, and an earlier build must still read ours.
        func testOldCommandRecordsAreSkippedOnLoadAndLeaveAtTheNextSaveInTheSameFormat() async throws {
            let seenAt = ISO8601DateFormatter().string(from: Date())
            func json(_ client: String, _ token: String) -> String {
                #"{"clientID":"\#(client)","lastTransport":"filesystem","sessionKey":"\#(token)","lastSeenAt":"\#(seenAt)"}"#
            }
            let commands = (0 ..< 3).map { json(execKey, "command-\($0)") }.joined(separator: ",")
            let original = #"{"records":{"\#(execKey)":[\#(commands)],"\#(bridgeKey)":[\#(json(bridgeKey, "old-bridge"))]}}"#
            let file = try installRoutingFile(records: [:])
            try Data(original.utf8).write(to: file)

            let manager = ServerNetworkManager()
            let commandRecords = await manager.debugRoutingRecordsForTesting(clientName: execKey)
            XCTAssertTrue(commandRecords.isEmpty)
            let bridgeRecords = await manager.debugRoutingRecordsForTesting(clientName: bridgeKey)
            XCTAssertEqual(bridgeRecords.map(\.sessionKey), ["old-bridge"])
            XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8), "Loading must not rewrite the file")

            let bridge = try await makeProductionMCPConnection(
                networkManager: manager, clientName: bridgeKey, sessionToken: "new-bridge"
            )
            await manager.updateRoutingRecordForConnection(bridge.connectionID, clientID: bridgeKey)
            await bridge.cleanup()

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let written = try decoder.decode(Build89RoutingFile.self, from: Data(contentsOf: file))
            XCTAssertEqual(Set(written.records.keys), [bridgeKey])
            XCTAssertEqual(written.records[bridgeKey]?.map(\.sessionKey), ["old-bridge", "new-bridge"])
        }

        /// The file as build 89 declares it. Do not update it with the app's own type.
        private struct Build89RoutingFile: Decodable {
            struct Record: Decodable {
                enum Transport: String, Decodable { case network, filesystem }
                var clientID: String
                var lastTransport: Transport
                var sessionKey: String?
                var lastWindowID: Int?
                var lastWorkspaceID: UUID?
                var lastWorkspaceInstanceNumber: Int?
                var lastConnectionUUID: UUID?
                var lastSeenAt: Date
            }

            var records: [String: [Record]]
        }

        /// Waits for something the app does in a task of its own.
        private func waitFor<Value: Sendable>(_ read: @Sendable () async -> Value?) async throws -> Value {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if let value = await read() { return value }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw XCTestError(.timeoutWhileWaiting)
        }

        private var execName: String {
            MCPFilesystemConstants.identity.cliExecClientName
        }

        private var execKey: String {
            ServerNetworkManager.clientStorageKey(execName)
        }

        private var bridgeKey: String {
            "routing file bridge"
        }

        private func bridgeRecord(sessionKey: String) -> MCPRoutingState.ClientRecord {
            MCPRoutingState.ClientRecord(
                clientID: bridgeKey, lastTransport: .filesystem, sessionKey: sessionKey, lastSeenAt: Date()
            )
        }

        /// Replaces the routing file for one test and puts the previous one back afterwards.
        private func installRoutingFile(records: [String: [MCPRoutingState.ClientRecord]]) throws -> URL {
            let file = MCPFilesystemConstants.identity.routingStateURL()
            let previous = try? Data(contentsOf: file)
            addTeardownBlock {
                if let previous {
                    try previous.write(to: file, options: .atomic)
                } else {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            MCPRoutingStateStore.save(MCPRoutingState(records: records))
            return file
        }

        /// A save replaces the file, so an unchanged file number means nothing was written.
        private func routingFileStamp(_ file: URL) throws -> [String] {
            let number = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
            return try [String(describing: number), String(decoding: Data(contentsOf: file), as: UTF8.self)]
        }

        /// The only window, with its tools on. Shared routing records and windows are put back afterwards.
        @MainActor
        private func makeSoleRoutableWindow() async throws -> WindowState {
            let manager = ServerNetworkManager.shared
            let previousWindows = WindowStatesManager.shared.allWindows
            addTeardownBlock { @MainActor in
                await manager.debugRestorePersistedRoutingFixtureForTesting()
                WindowStatesManager.shared.allWindows = previousWindows
            }
            await manager.debugInstallPersistedRoutingFixtureForTesting(records: [])
            let window = try await makeWindow(activeWorkspace: workspace(name: "Routable", root: "/tmp/routing-sole"))
            addTeardownBlock { @MainActor in
                _ = await window.mcpServer.setWindowToolsEnabled(false)
                WindowStatesManager.shared.allWindows = []
                WindowStatesManager.shared.clearInstanceAssignment(forWindowID: window.windowID)
                await window.tearDown()
            }
            WindowStatesManager.shared.allWindows = [window]
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let enabled = await window.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)
            return window
        }

        /// Nil means `operation` needed the main thread, which is blocked until it answers.
        @MainActor
        private func answerWhileMainThreadIsBlocked<Answer: Sendable>(
            _ operation: @escaping @Sendable () async throws -> Answer
        ) throws -> Answer? {
            let answer = OSAllocatedUnfairLock<Result<Answer, Error>?>(initialState: nil)
            let answered = DispatchSemaphore(value: 0)
            let task = Task.detached {
                let result: Result<Answer, Error>
                do { result = try await .success(operation()) } catch { result = .failure(error) }
                answer.withLock { $0 = result }
                answered.signal()
            }
            guard answered.wait(timeout: .now() + 10) == .success else {
                task.cancel()
                return nil
            }
            return try answer.withLock { $0 }?.get()
        }

        /// #1112: a registered window's real switch is held after the target ID is published and
        /// before its listener assigns the number. Live capture and MCP route recording made there
        /// keep durable outgoing metadata while live MCP pairs the target with nil, never the
        /// outgoing number; both advance once the target assignment is installed.
        @MainActor
        func testLiveCaptureAndRouteRecordQualifyInstanceNumberAcrossAssignmentGap() async throws {
            // Already normalized: route records are stored under `MCPClientIdentity.storageKey`.
            let clientName = "issue1112-routing-gap-tests"
            // Real manager persistence writes windowSessions.json; refuse to run outside the sandbox.
            _ = try WorkspaceTestProcessSandbox.validate()
            let sessionURL = WindowSessionStore.sessionFileURL()
            let previousSession = try? Data(contentsOf: sessionURL)
            addTeardownBlock {
                if let previousSession {
                    try? previousSession.write(to: sessionURL, options: .atomic)
                } else {
                    try? FileManager.default.removeItem(at: sessionURL)
                }
            }
            let sessionKey = "issue-1112-gap-\(UUID().uuidString)"
            let rootURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("issue-1112-gap-\(UUID().uuidString)", isDirectory: true)
            for name in ["outgoing", "target"] {
                try FileManager.default.createDirectory(
                    at: rootURL.appendingPathComponent(name), withIntermediateDirectories: true
                )
            }
            let outgoing = workspace(name: "Outgoing", root: rootURL.appendingPathComponent("outgoing").path)
            let target = workspace(name: "Target", root: rootURL.appendingPathComponent("target").path)
            let manager = ServerNetworkManager.shared
            let previousWindows = WindowStatesManager.shared.allWindows
            addTeardownBlock { @MainActor in
                await manager.debugRestorePersistedRoutingFixtureForTesting()
                WindowStatesManager.shared.allWindows = previousWindows
                try? FileManager.default.removeItem(at: rootURL)
            }
            await manager.debugInstallPersistedRoutingFixtureForTesting(records: [])
            WindowStatesManager.shared.allWindows = []
            // Exact numbering: Outgoing=3 (two earlier instances), Target=1; restored afterwards.
            let previousAllocator = WindowStatesManager.shared.replaceInstanceAllocatorStateForTesting()
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.replaceInstanceAllocatorStateForTesting(previousAllocator)
            }
            for _ in 1 ... 2 {
                WindowStatesManager.shared.recordWorkspaceSwitch(
                    forWindowID: WindowState.reserveWindowIDForTesting(),
                    to: outgoing
                )
            }
            let window = try await makeWindow(activeWorkspace: outgoing)
            addTeardownBlock { @MainActor in
                window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
                window.beginClose()
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
            }
            WindowStatesManager.shared.registerWindowState(window)
            let outgoingNumber = try XCTUnwrap(window.workspaceInstanceNumber(for: outgoing.id))
            XCTAssertEqual(outgoingNumber, 3)
            let connection = try await makeProductionMCPConnection(
                networkManager: manager,
                clientName: clientName,
                sessionToken: sessionKey
            )
            addTeardownBlock { await connection.cleanup() }
            let outgoingIdentity = await recordedIdentity(window, connection, clientName: clientName)
            XCTAssertEqual(outgoingIdentity.entry?.workspaceInstanceNumber, outgoingNumber)
            XCTAssertEqual(outgoingIdentity.record?.lastWorkspaceInstanceNumber, outgoingNumber)

            // Stable target affinities: one paired with the number this window carries into the gap,
            // one with the target's own settled number.
            let staleClient = "issue1112-stale-pair"
            let staleKey = "issue-1112-stale-\(UUID().uuidString)"
            let settledClient = "issue1112-settled-pair"
            let settledKey = "issue-1112-settled-\(UUID().uuidString)"
            await manager.debugInstallPersistedRoutingFixtureForTesting(records: [
                routingRecord(
                    clientName: staleClient,
                    sessionKey: staleKey,
                    windowID: window.windowID + 10000,
                    workspaceID: target.id,
                    instanceNumber: outgoingNumber
                ),
                routingRecord(
                    clientName: settledClient,
                    sessionKey: settledKey,
                    windowID: window.windowID + 10001,
                    workspaceID: target.id,
                    instanceNumber: 1
                )
            ])

            window.workspaceManager.workspaces.append(target)
            var departing: WindowSessionCaptureCandidate?
            var gapIdentity: (entry: WindowSessionEntry?, record: MCPRoutingState.ClientRecord?)?
            var gapWindowObject: [String: Any]?
            var gapStaleRoute: Int?
            var gapSettledRoute: Int?
            window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { [self] id in
                guard id == target.id else { return }
                XCTAssertEqual(window.workspaceManager.activeWorkspaceID, target.id)
                departing = window.sessionCaptureCandidate()
                gapIdentity = await recordedIdentity(window, connection, clientName: clientName)
                gapWindowObject = await debugWindowObject(window, connection, clientName: clientName)
                gapStaleRoute = await manager.debugPreferredWindowIDForTesting(clientName: staleClient, sessionKey: staleKey)
                gapSettledRoute = await manager.debugPreferredWindowIDForTesting(
                    clientName: settledClient,
                    sessionKey: settledKey
                )
            }
            _ = await window.workspaceManager.switchWorkspace(
                to: target,
                saveState: false,
                reason: "persistedMCPRoutingIdentityGapTest"
            )
            let gap = try XCTUnwrap(gapIdentity)
            XCTAssertEqual(gap.entry?.workspaceID, outgoing.id, "durable entry retains the last complete identity")
            // A second window took the outgoing workspace during the assignment gap.
            let fallback = try XCTUnwrap(departing)
            var live = try XCTUnwrap(gap.entry)
            live.lastFocusedAt = nil
            live.lastFocused = false
            live.sceneID = UUID()
            live.workspaceInstanceNumber = outgoingNumber + 1
            let owner = WindowSessionCaptureCandidate(windowID: window.windowID + 1, entry: live)
            let candidates = [fallback, owner]
            let snapshot = WindowSessionSnapshotBuilder.build(candidates: candidates, excludedWindowIDs: [])
            XCTAssertEqual(snapshot.windows, [live])
            let restore = WindowRestoreCoordinator(configuration: .init())
            XCTAssertEqual(restore.interruptedSnapshot(candidates: candidates, excluding: [], tabHosts: [:]).windows, [live])
            let sole = WindowSessionSnapshotBuilder.build(candidates: candidates, excludedWindowIDs: [owner.windowID])
            XCTAssertEqual(sole.windows, try [XCTUnwrap(fallback.entry)])
            XCTAssertEqual(gap.entry?.workspaceInstanceNumber, outgoingNumber)
            XCTAssertEqual(gap.entry?.workspaceName, outgoing.name)
            XCTAssertEqual(gap.entry?.primaryRepoPath, outgoing.repoPaths.first)
            XCTAssertEqual(gap.record?.lastWorkspaceID, target.id)
            XCTAssertNotNil(gap.record)
            XCTAssertNil(gap.record?.lastWorkspaceInstanceNumber, "routing record")
            XCTAssertEqual(gapWindowObject?["workspace_id"] as? String, target.id.uuidString)
            XCTAssertTrue(gapWindowObject?["workspace_instance_number"] is NSNull, "\(String(describing: gapWindowObject))")
            XCTAssertNil(gapStaleRoute, "the gap window must not satisfy a target pair carrying the outgoing number")
            XCTAssertNil(gapSettledRoute, "the gap window has no target number yet")

            let targetNumber = try XCTUnwrap(window.workspaceInstanceNumber(for: target.id))
            XCTAssertEqual(targetNumber, 1)
            let settled = await recordedIdentity(window, connection, clientName: clientName)
            XCTAssertEqual(settled.entry?.workspaceID, target.id)
            XCTAssertEqual(settled.entry?.workspaceInstanceNumber, targetNumber)
            XCTAssertEqual(settled.record?.lastWorkspaceID, target.id)
            XCTAssertEqual(settled.record?.lastWorkspaceInstanceNumber, targetNumber)
            let settledWindowObject = await debugWindowObject(window, connection, clientName: clientName)
            XCTAssertEqual(settledWindowObject?["workspace_instance_number"] as? Int, targetNumber)
            let settledRoute = await manager.debugPreferredWindowIDForTesting(
                clientName: settledClient,
                sessionKey: settledKey
            )
            XCTAssertEqual(settledRoute, window.windowID)
            let settledStaleRoute = await manager.debugPreferredWindowIDForTesting(
                clientName: staleClient,
                sessionKey: staleKey
            )
            XCTAssertNil(settledStaleRoute)

            // Durable gap capture remains outgoing, so it seeds nothing for the target. The live
            // incoming/null pair is diagnostics only and is never persisted as a restore identity.
            let restored = try WindowSessionSnapshot(
                version: 4,
                windows: [XCTUnwrap(outgoingIdentity.entry), XCTUnwrap(gap.entry)]
            )
            let liveAllocator = WindowStatesManager.shared.replaceInstanceAllocatorStateForTesting()
            WindowStatesManager.shared.preseedInstanceNumberStateForTesting(from: restored)
            let restoredTarget = WindowStatesManager.shared.recordWorkspaceSwitch(
                forWindowID: WindowState.reserveWindowIDForTesting(),
                to: target
            )
            let restoredOutgoing = WindowStatesManager.shared.recordWorkspaceSwitch(
                forWindowID: WindowState.reserveWindowIDForTesting(),
                to: outgoing
            )
            WindowStatesManager.shared.replaceInstanceAllocatorStateForTesting(liveAllocator)
            XCTAssertEqual(restoredTarget, 1)
            XCTAssertEqual(restoredOutgoing, 3)
        }

        @MainActor
        func testSettledAuthorityAdoptionCapturesAndRestoresFallbackIdentity() async throws {
            try await assertSettledAuthorityAdoption(clearsSelection: false, incumbentToken: false)
        }

        @MainActor
        func testSettledAuthorityAdoptionAfterNilPublicationCapturesFallback() async throws {
            try await assertSettledAuthorityAdoption(clearsSelection: true, incumbentToken: false)
        }

        @MainActor
        func testSettledAuthorityAdoptionRefusesOccupiedFallbackAndKeepsIncumbentToken() async throws {
            try await assertSettledAuthorityAdoption(clearsSelection: false, incumbentToken: true)
        }

        /// Authority reconciliation adopts without didSwitch only when the fallback is unoccupied.
        /// The incumbent window's persisted MCP token must survive the refused adoption.
        @MainActor
        private func assertSettledAuthorityAdoption(clearsSelection: Bool, incumbentToken: Bool) async throws {
            _ = try WorkspaceTestProcessSandbox.validate()
            let windows = WindowStatesManager.shared
            let network = ServerNetworkManager.shared
            let previousWindows = windows.allWindows
            let sessionURL = WindowSessionStore.sessionFileURL()
            let previousSession = try? Data(contentsOf: sessionURL)
            let previousAllocator = windows.replaceInstanceAllocatorStateForTesting()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("adoption-\(UUID())", isDirectory: true)
            for name in ["outgoing", "fallback"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            let outgoing = workspace(name: "Outgoing adoption", root: root.appendingPathComponent("outgoing").path)
            let fallback = workspace(name: "Fallback adoption", root: root.appendingPathComponent("fallback").path)
            let clientName = "adoption-routing-tests"
            let token = "adoption-\(UUID())"
            let lifetime = QuitGapLifetime()
            await network.debugInstallPersistedRoutingFixtureForTesting(records: [])
            windows.allWindows = []
            addTeardownBlock { @MainActor in
                for connection in lifetime.connections {
                    await connection.cleanup()
                }
                for window in lifetime.ownedWindows {
                    _ = await window.mcpServer.setWindowToolsEnabled(false)
                    window.beginClose()
                    await window.tearDown()
                    windows.unregisterWindowState(window)
                    windows.clearInstanceAssignment(forWindowID: window.windowID)
                }
                await windows.persistWindowSessionImmediately(reason: "adoptionFixtureCleanup")
                await network.debugRestorePersistedRoutingFixtureForTesting()
                windows.replaceInstanceAllocatorStateForTesting(previousAllocator)
                windows.allWindows = previousWindows
                if let previousSession {
                    try previousSession.write(to: sessionURL, options: .atomic)
                } else if FileManager.default.fileExists(atPath: sessionURL.path) {
                    try FileManager.default.removeItem(at: sessionURL)
                }
                try FileManager.default.removeItem(at: root)
            }
            let window = try await makeWindow(activeWorkspace: outgoing)
            lifetime.ownedWindows.append(window)
            windows.registerWindowState(window)
            XCTAssertNotNil(window.workspaceInstanceNumber(for: outgoing.id))
            var incumbentRecord: MCPRoutingState.ClientRecord?
            var incumbent: WindowState?
            if incumbentToken {
                let second = try await makeWindow(activeWorkspace: fallback)
                incumbent = second
                lifetime.ownedWindows.append(second)
                windows.registerWindowState(second)
                XCTAssertEqual(second.workspaceInstanceNumber(for: fallback.id), 1)
                try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
                let enabled = await second.mcpServer.setWindowToolsEnabled(true)
                XCTAssertTrue(enabled)
                let connection = try await makeProductionMCPConnection(networkManager: network, clientName: clientName, sessionToken: token)
                lifetime.connections.append(connection)
                let seeded = await network.debugSeedRoutingAffinityPayload(connectionID: connection.connectionID, windowID: second.windowID)
                XCTAssertEqual(seeded["persisted"] as? Bool, true)
                let records = await network.debugRoutingRecordsForTesting(clientName: clientName)
                incumbentRecord = try XCTUnwrap(records.first)
                XCTAssertEqual(incumbentRecord?.lastWorkspaceInstanceNumber, 1)
            }
            var switchNotifications = 0
            window.workspaceManager.addWorkspaceDidSwitchListener(label: "adoptionRegression") { _ in
                switchNotifications += 1
            }
            if clearsSelection {
                window.workspaceManager.applyDomainWorkspaceProjection(
                    [], fileURLsByWorkspaceID: [:], revisionsByWorkspaceID: [:],
                    digestsByWorkspaceID: [:], healthByWorkspaceID: [:], catalogRevision: 1,
                    preferredActiveWorkspaceID: nil, publicationSequence: UInt64.max - 1
                )
                XCTAssertNil(window.workspaceManager.activeWorkspaceID)
                XCTAssertNil(window.workspaceInstanceAssignment)
                XCTAssertNil(windows.currentInstanceNumber(forWindowID: window.windowID))
                XCTAssertNil(window.sessionCaptureCandidate().entry, "nil publication must discard outgoing identity")
            }
            window.workspaceManager.applyDomainWorkspaceProjection(
                [fallback], fileURLsByWorkspaceID: [:], revisionsByWorkspaceID: [:],
                digestsByWorkspaceID: [:], healthByWorkspaceID: [:], catalogRevision: 2,
                preferredActiveWorkspaceID: fallback.id, publicationSequence: UInt64.max
            )
            if incumbentToken {
                XCTAssertNil(window.workspaceManager.activeWorkspaceID)
                XCTAssertNil(window.sessionCaptureCandidate().entry)
            } else {
                XCTAssertEqual(window.workspaceManager.activeWorkspaceID, fallback.id)
            }
            XCTAssertFalse(window.workspaceManager.isSwitchingWorkspace)
            XCTAssertNil(window.workspaceManager.activeWorkspaceSwitch)
            XCTAssertEqual(switchNotifications, 0)
            if !incumbentToken {
                let entry = try XCTUnwrap(window.sessionCaptureCandidate().entry)
                XCTAssertEqual(entry.workspaceID, fallback.id)
                XCTAssertEqual(entry.workspaceName, fallback.name)
                XCTAssertEqual(entry.primaryRepoPath, fallback.repoPaths.first)
                XCTAssertEqual(entry.workspaceInstanceNumber, 1)
                XCTAssertEqual(window.workspaceInstanceNumber(for: fallback.id), 1)
            }
            if let incumbent {
                XCTAssertEqual(incumbent.workspaceInstanceNumber(for: fallback.id), 1)
                let preferred = await network.debugPreferredWindowIDForTesting(clientName: clientName, sessionKey: token)
                XCTAssertEqual(preferred, incumbent.windowID)
                XCTAssertNotEqual(preferred, window.windowID)
            }
            // Only the incumbent or the successful adopter is captured.
            let snapshot = WindowSessionSnapshot(version: 1, windows: windows.allWindows.compactMap { $0.sessionCaptureCandidate().entry })
            let saved = try JSONDecoder().decode(WindowSessionSnapshot.self, from: JSONEncoder().encode(snapshot))
            XCTAssertEqual(saved.windows.map(\.workspaceInstanceNumber), [1])
            for connection in lifetime.connections {
                await connection.cleanup()
            }
            lifetime.connections.removeAll()
            for old in windows.allWindows {
                _ = await old.mcpServer.setWindowToolsEnabled(false)
                old.beginClose()
                await old.tearDown()
                windows.unregisterWindowState(old)
            }
            windows.allWindows = []
            windows.replaceInstanceAllocatorStateForTesting()
            windows.preseedInstanceNumberStateForTesting(from: saved)
            var restored: [WindowState] = []
            for savedEntry in saved.windows {
                let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
                GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
                let newWindow = WindowState()
                GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
                lifetime.ownedWindows.append(newWindow)
                await newWindow.workspaceManager.awaitInitialized()
                newWindow.workspaceManager.workspaces = [fallback]
                windows.registerWindowState(newWindow)
                let completed = expectation(description: "adopted fallback restored")
                newWindow.applyWindowRestoreEntry(savedEntry) { completed.fulfill() }
                await fulfillment(of: [completed], timeout: 5)
                XCTAssertEqual(newWindow.workspaceManager.activeWorkspaceID, fallback.id)
                XCTAssertEqual(newWindow.sessionCaptureCandidate().entry?.workspaceID, fallback.id)
                XCTAssertEqual(newWindow.workspaceInstanceNumber(for: fallback.id), savedEntry.workspaceInstanceNumber)
                if incumbentToken {
                    let enabled = await newWindow.mcpServer.setWindowToolsEnabled(true)
                    XCTAssertTrue(enabled)
                }
                restored.append(newWindow)
            }
            if let incumbentRecord {
                await network.debugInstallPersistedRoutingFixtureForTesting(records: [incumbentRecord])
                let reconnect = try await makeProductionMCPConnection(networkManager: network, clientName: clientName, sessionToken: token)
                lifetime.connections.append(reconnect)
                _ = try await reconnect.client.listTools()
                let preferred = await network.debugPreferredWindowIDForTesting(clientName: clientName, sessionKey: token)
                let selected = await network.selectedWindow(for: reconnect.connectionID)
                XCTAssertEqual(restored.count, 1)
                XCTAssertEqual(preferred, restored[0].windowID)
                XCTAssertEqual(selected, restored[0].windowID, "real pre-call binding must reconnect to the incumbent")
            }
        }

        @MainActor
        func testManageWorkspacesNewWindowSwitchReusesAndBindsExistingWindow() async throws {
            _ = try WorkspaceTestProcessSandbox.validate()
            let registry = WindowStatesManager.shared
            let network = ServerNetworkManager.shared
            let previousWindows = registry.allWindows
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-reuse-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let owner = WindowState()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            registry.allWindows = []
            registry.registerWindowState(owner)
            await owner.workspaceManager.awaitInitialized()
            addTeardownBlock { @MainActor in
                _ = await owner.mcpServer.setWindowToolsEnabled(false)
                owner.beginClose()
                await owner.tearDown()
                registry.unregisterWindowState(owner)
                registry.clearInstanceAssignment(forWindowID: owner.windowID)
                registry.allWindows = previousWindows
                try FileManager.default.removeItem(at: root)
            }
            try await owner.workspaceManager.openWorkspace(fromFolderURL: root, behavior: .createNewWorkspace)
            let destination = try XCTUnwrap(owner.workspaceManager.activeWorkspace)
            await owner.workspaceManager.pollAndSaveStateAsync()
            await owner.workspaceManager.awaitOwnSavesForWindowClose()
            let inventory = await owner.workspaceManager.loadWorkspaceSnapshotFromDisk()
            XCTAssertTrue(inventory.contains { $0.id == destination.id })
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let enabled = await owner.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(enabled)
            let connection = try await makeProductionMCPConnection(networkManager: network, clientName: "manage-workspaces-reuse", sessionToken: UUID().uuidString)
            addTeardownBlock { await connection.cleanup() }
            let result = try await connection.client.callTool(name: "manage_workspaces", arguments: [
                "action": .string("switch"), "workspace": .string(destination.id.uuidString),
                "open_in_new_window": .bool(true), "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(result.isError, true, toolText(result))
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(toolText(result).utf8)) as? [String: Any])
            XCTAssertEqual(response["window_id"] as? Int, owner.windowID)
            let selected = await network.selectedWindow(for: connection.connectionID)
            XCTAssertEqual(selected, owner.windowID)
            XCTAssertEqual(registry.allWindows.map(\.windowID), [owner.windowID])
        }

        @MainActor
        func testSettledAdoptionSkipsRememberedAndQueuedRestoreReservation() {
            let windows = WindowStatesManager.shared
            let previous = windows.replaceInstanceAllocatorStateForTesting()
            defer { windows.replaceInstanceAllocatorStateForTesting(previous) }
            let fallback = workspace(name: "Reserved fallback", root: "/tmp/reserved-fallback")
            let outgoing = workspace(name: "Reserved outgoing", root: "/tmp/reserved-outgoing")
            let incumbent = WindowState.reserveWindowIDForTesting()
            let adopter = WindowState.reserveWindowIDForTesting()
            XCTAssertEqual(windows.recordWorkspaceSwitch(forWindowID: incumbent, to: fallback), 1)
            XCTAssertEqual(windows.recordWorkspaceSwitch(forWindowID: adopter, to: fallback), 2)
            _ = windows.recordWorkspaceSwitch(forWindowID: adopter, to: outgoing)
            let reservation = WindowSessionEntry(
                windowKind: .standard, workspaceID: fallback.id, workspaceName: fallback.name,
                isSystemWorkspace: false, isEphemeral: false, primaryRepoPath: fallback.repoPaths.first,
                lastFocused: false, workspaceInstanceNumber: 2
            )
            windows.preseedInstanceNumberStateForTesting(from: WindowSessionSnapshot(version: 1, windows: [reservation]))
            XCTAssertEqual(windows.recordWorkspaceSwitch(forWindowID: adopter, to: fallback, consumeRestoredNumbers: false), 3)
            XCTAssertEqual(windows.currentInstanceNumber(forWindowID: incumbent), 1)
            XCTAssertEqual(windows.recordWorkspaceSwitch(forWindowID: WindowState.reserveWindowIDForTesting(), to: fallback), 2)
        }

        /// Real quit/relaunch sequence: W1 previously owned S2 and is now T2. Returning to S
        /// is refused while W2 owns S3. A later switch to U must not transfer W2's token.
        @MainActor
        func testQuitInWorkspaceAssignmentGapRetainsStableClientWindowAcrossOrderedRestore() async throws {
            _ = try WorkspaceTestProcessSandbox.validate()
            let windows = WindowStatesManager.shared
            let network = ServerNetworkManager.shared
            let sessionURL = WindowSessionStore.sessionFileURL()
            let previousSession = try? Data(contentsOf: sessionURL)
            let previousWindows = windows.allWindows
            let previousTerminating = windows.isTerminating
            let previousAllocator = windows.replaceInstanceAllocatorStateForTesting()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("quit-gap-\(UUID())", isDirectory: true)
            for name in ["S", "T", "U"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            let sharedWorkspace = workspace(name: "S", root: root.appendingPathComponent("S").path)
            let outgoingWorkspace = workspace(name: "T", root: root.appendingPathComponent("T").path)
            let newWorkspace = workspace(name: "U", root: root.appendingPathComponent("U").path)
            let clientName = "quit-gap-routing-tests"
            let token = "quit-gap-\(UUID())"
            let gap = QuitGapGate()
            let lifetime = QuitGapLifetime()
            await network.debugInstallPersistedRoutingFixtureForTesting(records: [])
            windows.allWindows = []
            windows.setTerminatingForTesting(false)
            addTeardownBlock { @MainActor in
                await gap.open()
                if let task = lifetime.switchTask { _ = await task.value }
                for connection in lifetime.connections {
                    await connection.cleanup()
                }
                windows.setTerminatingForTesting(true)
                for window in lifetime.ownedWindows {
                    window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
                    _ = await window.mcpServer.setWindowToolsEnabled(false)
                    window.beginClose()
                    await window.tearDown()
                    windows.unregisterWindowState(window)
                    windows.clearInstanceAssignment(forWindowID: window.windowID)
                }
                // Drain/cancel the writer's pending debounce before restoring shared file state.
                await windows.persistWindowSessionImmediately(reason: "quitGapFixtureCleanup")
                await network.debugRestorePersistedRoutingFixtureForTesting()
                windows.replaceInstanceAllocatorStateForTesting(previousAllocator)
                windows.setTerminatingForTesting(previousTerminating)
                windows.allWindows = previousWindows
                if let previousSession {
                    try previousSession.write(to: sessionURL, options: .atomic)
                } else if FileManager.default.fileExists(atPath: sessionURL.path) {
                    try FileManager.default.removeItem(at: sessionURL)
                }
                try FileManager.default.removeItem(at: root)
            }
            // Reserve S1, then W1 owns S2 and remembers it after switching to T2.
            _ = windows.recordWorkspaceSwitch(forWindowID: WindowState.reserveWindowIDForTesting(), to: sharedWorkspace)
            let w1 = try await makeWindow(activeWorkspace: sharedWorkspace)
            lifetime.ownedWindows.append(w1)
            windows.registerWindowState(w1)
            XCTAssertEqual(w1.workspaceInstanceNumber(for: sharedWorkspace.id), 2)
            _ = windows.recordWorkspaceSwitch(forWindowID: WindowState.reserveWindowIDForTesting(), to: outgoingWorkspace)
            w1.workspaceManager.workspaces.append(outgoingWorkspace)
            _ = await w1.workspaceManager.switchWorkspace(to: outgoingWorkspace, saveState: false, reason: "quitGapOutgoing")
            XCTAssertEqual(w1.workspaceInstanceNumber(for: outgoingWorkspace.id), 2)
            let w2 = try await makeWindow(activeWorkspace: sharedWorkspace)
            lifetime.ownedWindows.append(w2)
            windows.registerWindowState(w2)
            XCTAssertEqual(w2.workspaceInstanceNumber(for: sharedWorkspace.id), 3)
            XCTAssertEqual(windows.allWindows.map(\.windowID), [w1.windowID, w2.windowID])
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let w2ToolsEnabled = await w2.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(w2ToolsEnabled)
            let original = try await makeProductionMCPConnection(networkManager: network, clientName: clientName, sessionToken: token)
            lifetime.connections.append(original)
            let seeded = await network.debugSeedRoutingAffinityPayload(connectionID: original.connectionID, windowID: w2.windowID)
            XCTAssertEqual(seeded["persisted"] as? Bool, true)
            let records = await network.debugRoutingRecordsForTesting(clientName: clientName)
            let record = try XCTUnwrap(records.first)
            XCTAssertEqual(record.lastWorkspaceID, sharedWorkspace.id)
            XCTAssertEqual(record.lastWorkspaceInstanceNumber, 3)
            XCTAssertEqual(record.lastWindowID, w2.windowID)
            let duplicate = await w1.workspaceManager.switchWorkspace(to: sharedWorkspace, saveState: false, reason: "quitGapReturn")
            XCTAssertFalse(duplicate.didSwitch)
            XCTAssertEqual(w1.workspaceManager.activeWorkspaceID, outgoingWorkspace.id)
            w1.workspaceManager.workspaces.append(newWorkspace)
            let reachedGap = expectation(description: "target published before assignment listener")
            w1.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { id in
                guard id == newWorkspace.id else { return }
                reachedGap.fulfill()
                await gap.hold()
            }
            lifetime.switchTask = Task { await w1.workspaceManager.switchWorkspace(to: newWorkspace, saveState: false, reason: "quitGapNewWorkspace") }
            await fulfillment(of: [reachedGap], timeout: 5)
            XCTAssertEqual(w1.workspaceManager.activeWorkspaceID, newWorkspace.id)
            XCTAssertNil(w1.workspaceInstanceNumber(for: newWorkspace.id), "live identity remains fail-closed")
            let livePreferred = await network.debugPreferredWindowIDForTesting(clientName: clientName, sessionKey: token)
            XCTAssertEqual(livePreferred, w2.windowID)
            // Same order as applicationShouldTerminate: fence first, then the final immediate write.
            let oracleInvocations = await OracleBackgroundInvocationRegistry()
            windows.signalTermination(oracleInvocations: oracleInvocations)
            await windows.persistWindowSessionImmediately(reason: "appShouldTerminate")
            let encoded = try Data(contentsOf: sessionURL)
            let final = try JSONDecoder().decode(WindowSessionSnapshot.self, from: encoded)
            XCTAssertEqual(final.windows.count, 2)
            guard final.windows.count == 2 else { return }
            XCTAssertEqual(final.windows[0].workspaceID, outgoingWorkspace.id)
            XCTAssertEqual(final.windows[0].workspaceInstanceNumber, 2)
            XCTAssertEqual(final.windows[1].workspaceID, sharedWorkspace.id)
            XCTAssertEqual(final.windows[1].workspaceInstanceNumber, 3)
            print("QUIT_GAP durable W1=\(final.windows[0].workspaceName ?? "nil"):\(final.windows[0].workspaceInstanceNumber.map(String.init) ?? "nil") W2=\(final.windows[1].workspaceName ?? "nil"):\(final.windows[1].workspaceInstanceNumber.map(String.init) ?? "nil")")
            // Let the old listener run while still terminating: it cannot allocate a repair number.
            await gap.open()
            _ = await lifetime.switchTask?.value
            lifetime.switchTask = nil
            XCTAssertNil(w1.workspaceInstanceNumber(for: newWorkspace.id))
            await original.cleanup()
            lifetime.connections.removeAll()
            for window in [w1, w2] {
                _ = await window.mcpServer.setWindowToolsEnabled(false)
                window.beginClose()
                await window.tearDown()
                windows.unregisterWindowState(window)
            }
            windows.allWindows = []
            windows.setTerminatingForTesting(false)
            windows.replaceInstanceAllocatorStateForTesting()
            windows.preseedInstanceNumberStateForTesting(from: final)
            // Real WindowState restore dispatch, in saved W1/W2 order, against a fresh allocator.
            var restored: [WindowState] = []
            for entry in final.windows {
                let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
                GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
                let window = WindowState()
                GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
                lifetime.ownedWindows.append(window)
                await window.workspaceManager.awaitInitialized()
                window.workspaceManager.workspaces = [sharedWorkspace, outgoingWorkspace]
                windows.registerWindowState(window)
                let applied = expectation(description: "saved entry restore completed")
                window.applyWindowRestoreEntry(entry) { applied.fulfill() }
                await fulfillment(of: [applied], timeout: 5)
                XCTAssertEqual(window.workspaceManager.activeWorkspaceID, entry.workspaceID)
                let restoredToolsEnabled = await window.mcpServer.setWindowToolsEnabled(true)
                XCTAssertTrue(restoredToolsEnabled)
                restored.append(window)
            }
            // Reload exactly the persisted token record, not a fresh route or numeric-window cache.
            await network.debugInstallPersistedRoutingFixtureForTesting(records: [record])
            let reconnect = try await makeProductionMCPConnection(networkManager: network, clientName: clientName, sessionToken: token)
            lifetime.connections.append(reconnect)
            _ = try await reconnect.client.listTools()
            let preferred = await network.debugPreferredWindowIDForTesting(clientName: clientName, sessionKey: token)
            let selected = await network.selectedWindow(for: reconnect.connectionID)
            print("QUIT_GAP reconnect preferred=\(preferred.map(String.init) ?? "nil") restoredW1=\(restored[0].windowID) restoredW2=\(restored[1].windowID)")
            XCTAssertNotEqual(preferred, restored[0].windowID, "S3 must never be transferred to W1")
            XCTAssertEqual(preferred, restored[1].windowID, "completed restore retains original W2")
            XCTAssertEqual(selected, restored[1].windowID, "real reconnect/pre-call binding reaches W2")
        }

        @MainActor
        private final class QuitGapLifetime {
            var ownedWindows: [WindowState] = []
            var switchTask: Task<WorkspaceSwitchResult, Never>?
            var connections: [Issue862ProductionMCPConnection] = []
        }

        private actor QuitGapGate {
            private var isOpen = false
            private var held: [CheckedContinuation<Void, Never>] = []
            func hold() async {
                if !isOpen { await withCheckedContinuation { held.append($0) } }
            }

            func open() {
                isOpen = true
                let waiting = held
                held.removeAll()
                waiting.forEach { $0.resume() }
            }
        }

        @MainActor
        func testDurableCaptureOmitsUnassignedAndDoesNotResurrectAfterPublishedDeparture() async throws {
            _ = try WorkspaceTestProcessSandbox.validate()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("coherent-capture-\(UUID())", isDirectory: true)
            for name in ["outgoing", "incoming"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            addTeardownBlock { try FileManager.default.removeItem(at: root) }
            let outgoing = workspace(name: "Outgoing coherent", root: root.appendingPathComponent("outgoing").path)
            let incoming = workspace(name: "Incoming unassigned", root: root.appendingPathComponent("incoming").path)
            let system = WorkspaceModel(name: "System", repoPaths: [], isSystemWorkspace: true)
            let ephemeral = WorkspaceModel(name: "Transient", repoPaths: [], ephemeralFlag: true)
            for departure in [nil, system, ephemeral] as [WorkspaceModel?] {
                let window = try await makeWindow(activeWorkspace: outgoing)
                addTeardownBlock { @MainActor in
                    window.beginClose()
                    await window.tearDown()
                }
                let manager = window.workspaceManager
                manager.workspaces.append(incoming)
                if let departure { manager.workspaces.append(departure) }
                XCTAssertNil(window.sessionCaptureCandidate().entry, "no coherent number exists yet")
                // Installation must capture without relying on an intervening persist.
                window.setWorkspaceInstanceAssignment(.init(workspaceID: outgoing.id, number: 7))
                manager.activeWorkspace = incoming
                XCTAssertNil(window.sessionCaptureCandidate().entry, "a settled selection is not an outgoing switch gap")
                XCTAssertNil(window.workspaceInstanceNumber(for: incoming.id))
                window.setWorkspaceInstanceAssignment(.init(workspaceID: incoming.id, number: 9))
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceID, incoming.id)
                // No capture between departure and return: invalidation belongs to publication,
                // not just a persist path or the asynchronous switch flag.
                manager.activeWorkspace = departure
                manager.activeWorkspace = outgoing
                XCTAssertNil(window.sessionCaptureCandidate().entry, "a settled departure cannot resurrect incoming S9")
                window.setWorkspaceInstanceAssignment(.init(workspaceID: outgoing.id, number: 11))
                XCTAssertEqual(window.sessionCaptureCandidate().entry?.workspaceInstanceNumber, 11)
                window.beginClose()
                await window.tearDown()
            }
        }

        /// The diagnostics routing snapshot's object for `window`.
        @MainActor
        private func debugWindowObject(
            _ window: WindowState,
            _ connection: Issue862ProductionMCPConnection,
            clientName: String
        ) async -> [String: Any]? {
            let payload = await ServerNetworkManager.shared.debugRoutingSnapshotPayload(
                currentConnectionID: connection.connectionID,
                requestedConnectionID: nil,
                clientNameFilter: clientName,
                includeRecords: false,
                includeWindows: true
            )
            return (payload["windows"] as? [[String: Any]])?.first { $0["window_id"] as? Int == window.windowID }
        }

        /// The entry the manager persists for `window` (decoded from windowSessions.json after a real
        /// `persistWindowSessionImmediately`) and the MCP route record written for it right now.
        @MainActor
        private func recordedIdentity(
            _ window: WindowState,
            _ connection: Issue862ProductionMCPConnection,
            clientName: String
        ) async -> (entry: WindowSessionEntry?, record: MCPRoutingState.ClientRecord?) {
            let sessionURL = WindowSessionStore.sessionFileURL()
            try? FileManager.default.removeItem(at: sessionURL)
            await WindowStatesManager.shared.persistWindowSessionImmediately(reason: "issue1112RoutingGapTest")
            let entry = (try? Data(contentsOf: sessionURL))
                .flatMap { try? JSONDecoder().decode(WindowSessionSnapshot.self, from: $0) }?
                .windows.first
            let payload = await ServerNetworkManager.shared.debugSeedRoutingAffinityPayload(
                connectionID: connection.connectionID,
                windowID: window.windowID
            )
            XCTAssertEqual(payload["persisted"] as? Bool, true, "\(payload)")
            let records = await ServerNetworkManager.shared.debugRoutingRecordsForTesting(clientName: clientName)
            return (entry, records.first)
        }

        func testReusedNumericWindowIDDoesNotRouteWorkspaceAToLiveWorkspaceB() async {
            let clientName = "Issue862RoutingTests"
            let sessionKey = "issue-862-reused-window"
            let workspaceA = UUID()
            let workspaceB = UUID()
            let reusedWindowID = 17
            let manager = ServerNetworkManager()
            let record = routingRecord(
                clientName: clientName,
                sessionKey: sessionKey,
                windowID: reusedWindowID,
                workspaceID: workspaceA,
                instanceNumber: 1
            )

            await manager.debugInstallPersistedRoutingFixtureForTesting(
                records: [record],
                cachedWindowIDs: [sessionKey: reusedWindowID]
            )
            await manager.debugSetRoutingWindowSnapshotForTesting([
                MCPRoutingWindowSnapshot(
                    workspaceID: workspaceB,
                    instanceNumber: 1,
                    windowID: reusedWindowID
                )
            ])

            let selectedWindowID = await manager.debugPreferredWindowIDForTesting(
                clientName: clientName,
                sessionKey: sessionKey
            )

            XCTAssertNil(selectedWindowID)
            let retainedRecord = await (manager.debugRoutingRecordsForTesting(clientName: clientName)).first
            XCTAssertEqual(retainedRecord?.lastWorkspaceID, workspaceA)
            XCTAssertEqual(retainedRecord?.lastWorkspaceInstanceNumber, 1)
            XCTAssertNil(retainedRecord?.lastWindowID)
        }

        func testStableWorkspaceARestoresUnderNewNumericWindowID() async {
            let clientName = "Issue862RoutingTests"
            let sessionKey = "issue-862-restored-window"
            let workspaceA = UUID()
            let oldWindowID = 17
            let restoredWindowID = 43
            let manager = ServerNetworkManager()
            let record = routingRecord(
                clientName: clientName,
                sessionKey: sessionKey,
                windowID: oldWindowID,
                workspaceID: workspaceA,
                instanceNumber: 1
            )

            await manager.debugInstallPersistedRoutingFixtureForTesting(
                records: [record],
                cachedWindowIDs: [sessionKey: oldWindowID]
            )
            await manager.debugSetRoutingWindowSnapshotForTesting([
                MCPRoutingWindowSnapshot(
                    workspaceID: workspaceA,
                    instanceNumber: 1,
                    windowID: restoredWindowID
                )
            ])

            let selectedWindowID = await manager.debugPreferredWindowIDForTesting(
                clientName: clientName,
                sessionKey: sessionKey
            )

            XCTAssertEqual(selectedWindowID, restoredWindowID)
            let retainedRecord = await (manager.debugRoutingRecordsForTesting(clientName: clientName)).first
            XCTAssertEqual(retainedRecord?.lastWorkspaceID, workspaceA)
            XCTAssertEqual(retainedRecord?.lastWorkspaceInstanceNumber, 1)
        }

        @MainActor
        private func makeWindow(activeWorkspace: WorkspaceModel) async throws -> WindowState {
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
            let window = WindowState()
            await window.workspaceManager.awaitInitialized()
            window.workspaceManager.workspaces = [activeWorkspace]
            _ = await window.workspaceManager.switchWorkspace(
                to: activeWorkspace,
                saveState: false,
                reason: "persistedMCPRoutingIdentityTest"
            )
            return window
        }

        private func workspace(name: String, root: String) -> WorkspaceModel {
            WorkspaceModel(name: name, repoPaths: [root])
        }

        private func toolText(_ result: (content: [MCP.Tool.Content], isError: Bool?)) -> String {
            result.content.compactMap { content -> String? in
                if case let .text(text, _, _) = content {
                    return text
                }
                return nil
            }.joined(separator: "\n")
        }

        private func makeProductionMCPConnection(
            networkManager: ServerNetworkManager,
            clientName: String,
            sessionToken: String,
            requireAppManagedAdmission: Bool = false,
            registeringLikeTheApp: Bool = false
        ) async throws -> Issue862ProductionMCPConnection {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            defer {
                for descriptor in descriptors where descriptor >= 0 {
                    Darwin.close(descriptor)
                }
            }

            let connectionID = UUID()
            let wasNetworkManagerRunning = await networkManager.isRunning()
            let connectionManager = try BootstrapSocketConnectionManager(
                connectionID: connectionID,
                sessionToken: sessionToken,
                clientPid: Int(getpid()),
                observedKernelPeerPID: Int(getpid()),
                clientName: clientName,
                purpose: .unknown,
                connectedFD: descriptors[0],
                parentManager: networkManager
            )
            descriptors[0] = -1
            let clientTransport = try UnixSocketMCPTransport(
                connectedFD: descriptors[1],
                connectionID: connectionID,
                correlationConnectionID: sessionToken
            )
            descriptors[1] = -1
            if registeringLikeTheApp {
                // Puts the manager in its running state without a listener. It adds no connection.
                _ = await networkManager.debugBootstrapAdmissionHasCapacityForTesting(sessionToken: sessionToken)
                let registered = await networkManager.registerAndStartBootstrapConnection(
                    connectionID: connectionID,
                    lifecycleGeneration: networkManager.lifecycleGeneration,
                    sessionToken: sessionToken,
                    processIdentity: BootstrapClientProcessIdentity(
                        claimedPID: Int(getpid()), observedKernelPID: Int(getpid())
                    ),
                    clientName: clientName,
                    manager: connectionManager
                )
                XCTAssertTrue(registered)
            } else {
                await networkManager.debugInstallDirectAdmissionConnectionForTesting(
                    connectionID: connectionID,
                    connection: connectionManager,
                    pendingClientID: clientName
                )
                _ = await networkManager.debugInstallConnectionLimiterForTesting(connectionID: connectionID)
                await networkManager.debugSetObservedPeerPIDForTesting(Int(getpid()), connectionID: connectionID)
            }

            do {
                if !registeringLikeTheApp {
                    try await connectionManager.start { info in
                        guard info.name == clientName else { return false }
                        guard requireAppManagedAdmission else { return true }
                        return await networkManager.authorizeAutomaticAppManagedAgentAdmission(
                            connectionID: connectionID, clientName: info.name, verifiedBundledHelperPID: Int(getpid())
                        )
                    }
                }
                let client = Client(name: clientName, version: "1.0")
                _ = try await client.connect(transport: clientTransport)
                return Issue862ProductionMCPConnection(
                    client: client,
                    connectionID: connectionID,
                    connectionManager: connectionManager,
                    networkManager: networkManager,
                    wasNetworkManagerRunning: wasNetworkManagerRunning
                )
            } catch {
                await clientTransport.disconnect()
                await connectionManager.stop()
                await networkManager.debugRemoveConnection(connectionID)
                if !wasNetworkManagerRunning {
                    await networkManager.stop()
                }
                throw error
            }
        }

        private func routingRecord(
            clientName: String,
            sessionKey: String,
            windowID: Int,
            workspaceID: UUID,
            instanceNumber: Int
        ) -> MCPRoutingState.ClientRecord {
            MCPRoutingState.ClientRecord(
                clientID: clientName,
                lastTransport: .network,
                sessionKey: sessionKey,
                lastWindowID: windowID,
                lastWorkspaceID: workspaceID,
                lastWorkspaceInstanceNumber: instanceNumber,
                lastConnectionUUID: UUID(),
                lastSeenAt: Date()
            )
        }
    }

    private struct Issue862ProductionMCPConnection {
        let client: Client
        let connectionID: UUID
        let connectionManager: BootstrapSocketConnectionManager
        let networkManager: ServerNetworkManager
        let wasNetworkManagerRunning: Bool

        func cleanup() async {
            await client.disconnect()
            await connectionManager.stop()
            await networkManager.debugRemoveConnection(connectionID)
            if !wasNetworkManagerRunning {
                await networkManager.stop()
            }
        }
    }
#endif
