import Foundation
@testable import RepoPromptApp
import RepoPromptShared
import RepoPromptWorkspaceContext
import XCTest

private actor OffMainRouteBarrier {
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

extension MCPRunRouteBindingsTests {
    func testRouteBindingLookupTransferRollbackAndPendingTablesFinishWithMainThreadBlocked() throws {
        let routeIdentity = MCPRouteIdentityAllocator.allocateHost()
        let workspaceID = UUID()
        let tabID = UUID()
        let runID = UUID()
        let firstConnectionID = UUID()
        let secondConnectionID = UUID()
        let windowID = routeIdentity.routeID
        let managerIdentity = ObjectIdentifier(self)

        let verified = try answerWithMainThreadBlocked { () async throws -> Bool in
            let route = MCPHostRouteResources(identity: routeIdentity, coordinator: nil)
            let bindings = route.runRouteBindings

            var snapshot = MCPTabContextSnapshot(
                tabID: tabID,
                windowID: windowID,
                workspaceID: workspaceID,
                promptText: "off-main",
                selection: StoredSelection(),
                selectedMetaPromptIDs: [],
                tabName: "Tab",
                runID: runID,
                explicitlyBound: true,
                bindingGeneration: bindings.takeBindingGeneration()
            )
            snapshot.routeOwnerIdentity = ObjectIdentifier(route)

            // Pending-context, last-context, and detached-context tables work off-main.
            let queuedCount = bindings.pendingRunScopedTabContexts.enqueueReplacing(
                snapshot,
                clientName: "codex",
                windowID: windowID
            )
            guard queuedCount == 1,
                  bindings.pendingRunScopedTabContexts.contains(clientName: "codex", windowID: windowID, runID: runID)
            else { return false }
            let popped = bindings.pendingRunScopedTabContexts.pop(clientName: "codex", windowID: windowID, runID: runID)
            guard popped.context?.tabID == tabID, popped.remaining == 0 else { return false }

            bindings.lastContextByClientAndWindow["codex"] = [windowID: snapshot]
            guard bindings.lastContextByClientAndWindow["codex"]?[windowID]?.tabID == tabID else { return false }

            bindings.detachedContextBuilderTabContextByRunID[runID] = .init(
                connectionID: firstConnectionID,
                context: snapshot
            )
            guard bindings.detachedContextBuilderTabContextByRunID.removeValue(forKey: runID)?.connectionID == firstConnectionID else {
                return false
            }

            // Pending policy admission, lookup, transfer, and cleanup work off-main.
            let originReceipt = MCPRunRoutingCleanupReceipt(
                managerIdentity: managerIdentity,
                policyID: UUID(),
                runID: runID,
                routeID: windowID,
                routingAuthorityGeneration: 1,
                routingWaitGeneration: nil,
                routeOwner: route,
                providerContextResolver: { nil },
                usesExplicitProviderContext: false
            )
            guard let token = bindings.beginPendingPolicy(
                connectionID: firstConnectionID,
                runID: runID,
                windowID: windowID,
                cleanupReceipt: originReceipt
            ) else { return false }
            bindings.tabContextByConnectionID[firstConnectionID] = snapshot

            guard bindings.isCurrent(token),
                  bindings.pendingPolicyTokenIDByRunID[runID] == token.id,
                  bindings.connectionID(forRunID: runID) == firstConnectionID,
                  bindings.hasCurrentMapping(runID: runID, connectionID: firstConnectionID, expectedTabID: tabID),
                  bindings.currentRun(for: firstConnectionID)?.runID == runID,
                  bindings.liveRunIDsBound(toTabID: tabID) == [runID]
            else { return false }

            let successorReceipt = MCPRunRoutingCleanupReceipt(
                managerIdentity: managerIdentity,
                policyID: UUID(),
                runID: runID,
                routeID: windowID,
                routingAuthorityGeneration: 2,
                routingWaitGeneration: nil,
                routeOwner: route,
                providerContextResolver: { nil },
                usesExplicitProviderContext: false
            )
            guard bindings.transferProcessConnection(firstConnectionID, from: originReceipt, to: successorReceipt),
                  !bindings.isCurrent(token),
                  bindings.cleanupOwnership(for: firstConnectionID)?.policyID == successorReceipt.policyID
            else { return false }

            var removedConnectionIDs: [UUID] = []
            bindings.consumeCleanup(successorReceipt) { removed in
                removedConnectionIDs.append(removed)
                bindings.tabContextByConnectionID.removeValue(forKey: removed)
            }
            guard removedConnectionIDs == [firstConnectionID],
                  bindings.connectionID(forRunID: runID) == nil,
                  !bindings.hasRetainedCleanupOwnership
            else { return false }

            // Direct registration + rollback also complete off-main.
            guard case .registered(displacedConnectionID: nil) = bindings.register(
                connectionID: firstConnectionID,
                runID: runID,
                windowID: windowID
            ) else { return false }
            guard let rollbackToken = bindings.beginPendingPolicy(
                connectionID: secondConnectionID,
                runID: runID,
                windowID: windowID
            ) else { return false }
            guard bindings.rollback(rollbackToken, removingContext: {}),
                  bindings.connectionID(forRunID: runID) == firstConnectionID
            else { return false }

            return true
        }

        XCTAssertEqual(verified, true, "MCPRunRouteBindings must not touch the main thread")
    }

    @MainActor
    func testTeardownPublicationCoordinatorWaitsPublishesAndCancelsWithMainThreadBlocked() throws {
        let runID = UUID()
        let publishedConnectionID = UUID()
        let cancelledConnectionID = UUID()

        let outcomes = try answerWithMainThreadBlocked { () async -> [ContextBuilderTeardownPublicationOutcome] in
            let coordinator = ContextBuilderTeardownPublicationCoordinator()
            let started = OffMainRouteBarrier()

            let waiterTask = Task {
                await started.enterAndWait()
                return await coordinator.wait(runID: runID, connectionID: publishedConnectionID, timeoutSeconds: 10)
            }
            await started.waitUntilEntered()
            await started.release()
            coordinator.publish(.peerEOFDetached, runID: runID, connectionID: publishedConnectionID)
            let publishedOutcome = await waiterTask.value

            let cancelledTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await coordinator.wait(runID: runID, connectionID: cancelledConnectionID, timeoutSeconds: 10)
            }
            let cancelledOutcome = await cancelledTask.value
            return [publishedOutcome, cancelledOutcome]
        }

        let unwrapped = try XCTUnwrap(outcomes, "ContextBuilderTeardownPublicationCoordinator must not touch the main thread")
        XCTAssertEqual(unwrapped, [.peerEOFDetached, .cancelled])
    }
}
