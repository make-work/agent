import Foundation
import os
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptShared
import RepoPromptWorkspaceContext
import XCTest

private actor OffMainExecutionGate {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let pending = entryWaiters
        entryWaiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
        guard !released else { return }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                releaseWaiters.append(continuation)
            }
        }
    }

    func waitUntilEntered() async {
        if entered {
            return
        }
        await withCheckedContinuation { continuation in
            if entered {
                continuation.resume()
            } else {
                entryWaiters.append(continuation)
            }
        }
    }

    func release() {
        released = true
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

extension MCPHostRouteResourceTests {
    func testToolExecutionRuntimeDispatchWindowIndexingAndIdleWaitFinishWithMainThreadBlocked() throws {
        let ownerIdentity = ObjectIdentifier(self)
        let routeWindowID = 101
        let explicitWindowID = 202
        let otherWindowID = 303
        let runID = UUID()
        let connectionID = UUID()
        let childSessionID = UUID()

        let verified = try answerWithMainThreadBlocked { () async throws -> Bool in
            let runtime = MCPToolExecutionRuntime()
            let bodyGate = OffMainExecutionGate()

            let explicitHint = MCPExplicitWindowRoutingHint(
                connectionID: connectionID,
                toolName: "read_file",
                windowID: explicitWindowID,
                windowStateIdentity: ownerIdentity,
                serverViewModelIdentity: ownerIdentity,
                provenance: .hiddenWindowArgument
            )
            let metadata = MCPRequestMetadata(
                connectionID: connectionID,
                clientName: "external-client",
                windowID: routeWindowID,
                explicitWindowRoutingHint: explicitHint
            )
            let invocation = MCPAppToolInvocation(
                toolName: "read_file",
                windowID: routeWindowID,
                context: ToolInvocationContext(
                    origin: .trustedLocal,
                    invocationID: UUID(),
                    requestID: nil,
                    toolName: "read_file",
                    metadata: metadata,
                    dispatchAuthorization: nil
                )
            )

            let executionTask = Task {
                try await runtime.execute(
                    invocation,
                    ownerIdentity: ownerIdentity,
                    indexedRunID: runID,
                    owningRunID: runID,
                    validateInvocation: { _, _, _ in true }
                ) {
                    await bodyGate.enterAndWait()
                    return "ok"
                }
            }

            await bodyGate.waitUntilEntered()
            let indexedForExplicitWindow = runtime.executionIDs(windowID: explicitWindowID)
            let indexedForConnection = runtime.executionIDs(connectionID: connectionID)
            guard runtime.activeExecutionCount == 1,
                  indexedForExplicitWindow.count == 1,
                  indexedForExplicitWindow == indexedForConnection,
                  runtime.executionIDs(windowID: routeWindowID).isEmpty,
                  runtime.hasActiveToolExecutions(runID: runID)
            else {
                await bodyGate.release()
                _ = try? await executionTask.value
                return false
            }

            // Register a second execution on another window and verify window-scoped cancellation
            // leaves the explicit-window call untouched while cancelling the other window's call.
            let cancelledOther = OSAllocatedUnfairLock(initialState: false)
            let otherExecutionID = UUID()
            runtime.registerToolExecution(
                executionID: otherExecutionID,
                runID: nil,
                connectionID: nil,
                windowID: otherWindowID,
                toolName: "search",
                cancel: { cancelledOther.withLock { $0 = true } }
            )
            guard runtime.executionIDs(windowID: otherWindowID) == [otherExecutionID] else {
                await bodyGate.release()
                _ = try? await executionTask.value
                return false
            }
            let cancelledCount = runtime.cancelActiveToolsForWindow(windowID: otherWindowID, reason: "window_closed")
            guard cancelledCount == 1,
                  cancelledOther.withLock({ $0 }),
                  runtime.executionIDs(windowID: otherWindowID).isEmpty,
                  runtime.executionIDs(windowID: explicitWindowID) == indexedForExplicitWindow
            else {
                await bodyGate.release()
                _ = try? await executionTask.value
                return false
            }

            // Wait for run idle off-main via a barrier, never a sleep.
            let idleStarted = OffMainExecutionGate()
            let idleTask = Task {
                await idleStarted.enterAndWait()
                try await runtime.awaitNoActiveToolExecutions(runID: runID)
                return runtime.hasActiveToolExecutions(runID: runID)
            }
            await idleStarted.waitUntilEntered()
            await idleStarted.release()
            await bodyGate.release()

            let reply = try await executionTask.value
            let stillActiveAfterIdle = try await idleTask.value
            guard reply == "ok",
                  !stillActiveAfterIdle,
                  runtime.activeExecutionCount == 0,
                  runtime.executionIDs(windowID: explicitWindowID).isEmpty,
                  runtime.toolEndedCount(runID: runID) == 1
            else { return false }

            // Wait scopes also stay off-main.
            let scope = runtime.beginAgentRunWaitScope(
                parentRunID: runID,
                metadata: metadata,
                sessionIDs: [childSessionID],
                timeoutSeconds: 60
            )
            guard runtime.hasActiveChildAgentRunWaits(runID: runID),
                  runtime.waitScopeCount(parentRunID: runID) == 1
            else { return false }
            runtime.endAgentRunWaitScope(
                scope.token,
                completion: AgentRunWaitScopeCompletion(
                    reason: .cancelled,
                    result: nil,
                    winnerSessionID: nil,
                    pendingSessionIDs: [],
                    errorDescription: nil
                )
            )
            guard !runtime.hasActiveChildAgentRunWaits(runID: runID) else { return false }

            return true
        }

        XCTAssertEqual(verified, true, "MCPToolExecutionRuntime dispatch and window indexing must not touch the main thread")
    }

    @MainActor
    func testHostRouteResourcesRegistrationPublicationAndCleanupFinishWithMainThreadBlocked() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("host-route-offmain-\(UUID())")
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: UUID().uuidString,
            storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }

        let routeIdentity = MCPRouteIdentityAllocator.allocateHost()
        let managerIdentity = ObjectIdentifier(self)
        var workspace = WorkspaceModel(name: "Off-main route", repoPaths: [])
        let tab = ComposeTabState()
        workspace.composeTabs = [tab]
        workspace.activeComposeTabID = tab.id
        let documentURL = runtime.configuration.workspaceStorageDirectory.appendingPathComponent("route-\(workspace.id).json")
        _ = try await DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: routeIdentity.routeID)
            .create(workspace, fileURL: documentURL)

        let workspaceID = workspace.id
        let tabID = tab.id
        let runID = UUID()
        let connectionID = UUID()

        let verified = try answerWithMainThreadBlocked { () async throws -> Bool in
            let route = MCPHostRouteResources(
                identity: routeIdentity,
                coordinator: runtime.routingCoordinator,
                runtime: runtime
            )
            guard let descriptor = await route.ensureRegistered(
                workspaceID: workspaceID,
                contextID: tabID,
                revision: 1
            ), descriptor.windowID == routeIdentity.routeID else { return false }

            let receipt = MCPRunRoutingCleanupReceipt(
                managerIdentity: managerIdentity,
                policyID: UUID(),
                runID: runID,
                routeID: routeIdentity.routeID,
                routingAuthorityGeneration: 1,
                routingWaitGeneration: nil,
                routeOwner: route,
                providerContextResolver: { nil },
                usesExplicitProviderContext: false
            )
            guard var token = route.runRouteBindings.beginPendingPolicy(
                connectionID: connectionID,
                runID: runID,
                windowID: routeIdentity.routeID,
                cleanupReceipt: receipt
            ) else { return false }
            token.validateProviderCarrier = { true }

            var snapshot = MCPTabContextSnapshot(
                tabID: tabID,
                windowID: routeIdentity.routeID,
                workspaceID: workspaceID,
                promptText: "",
                selection: StoredSelection(),
                selectedMetaPromptIDs: [],
                tabName: "Tab",
                runID: runID,
                explicitlyBound: true,
                bindingGeneration: route.runRouteBindings.takeBindingGeneration()
            )
            snapshot.routeOwnerIdentity = ObjectIdentifier(route)
            route.runRouteBindings.tabContextByConnectionID[connectionID] = snapshot
            route.enqueueBindingPublication(
                connectionID: connectionID,
                context: snapshot,
                ownership: receipt.mappingOwnership
            )

            guard await route.canCommitPendingPolicy(receipt, token: token) else { return false }

            let metadata = MCPRequestMetadata(
                connectionID: connectionID,
                clientName: "codex",
                windowID: routeIdentity.routeID
            )
            let connection = try route.fileReadConnection(metadata: metadata, workspaceID: workspaceID)
            let readHandle = try await route.fileReadHandle(for: connection)
            guard route.fileReadConnectionIsCurrent(connection),
                  readHandle.context == DomainContextIdentity(workspaceID: workspaceID, contextID: tabID)
            else { return false }

            let supportWithoutCatalog = await route.activeRouteToolSupport(
                connectionID: connectionID,
                discovery: false,
                receipt: receipt
            )
            guard supportWithoutCatalog == .none else { return false }

            await route.consumeCleanup(receipt)
            guard route.runRouteBindings.tabContextByConnectionID[connectionID] == nil,
                  !route.fileReadConnectionIsCurrent(connection)
            else { return false }

            await route.closeDomainRoute()
            guard route.isClosing, route.descriptor == nil else { return false }

            return true
        }

        XCTAssertEqual(verified, true, "MCPHostRouteResources registration, publication, and cleanup must not touch the main thread")
    }
}
