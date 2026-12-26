import RepoPromptMCPServer
import RepoPromptSettingsCore

// MARK: - Connection Management Components

import Combine
import CryptoKit
import Darwin
import Dispatch
import Foundation
import Logging
import MCP
import Ontology
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptWorkspaceContext
import SwiftUI

private let log = mcpConnectionManagerLog

extension ServerNetworkManager {
    private func captureBootstrapReplacementCredit(
        sessionToken: String
    ) -> BootstrapReplacementCredit? {
        guard let predecessorConnectionID = currentBootstrapReplacementConnectionID(
            forSessionToken: sessionToken
        ),
            let predecessor = connections[predecessorConnectionID],
            !predecessor.isFilesystemBacked,
            let predecessorLifecycleGeneration = connectionLifecycleGenerationByID[predecessorConnectionID],
            isCurrentLifecycle(predecessorLifecycleGeneration),
            capabilityTokenByConnection[predecessorConnectionID] == sessionToken
        else { return nil }
        return BootstrapReplacementCredit(
            sessionToken: sessionToken,
            predecessorConnectionID: predecessorConnectionID,
            predecessorConnectionIdentity: ObjectIdentifier(predecessor as AnyObject),
            predecessorLifecycleGeneration: predecessorLifecycleGeneration,
            tokenBindingGeneration: sessionTokenBindingGeneration[sessionToken, default: 0]
        )
    }

    func isCurrentBootstrapAdmissionClaim(
        sessionToken: String,
        connectionID: UUID,
        lifecycleGeneration: UInt64
    ) -> Bool {
        guard let claim = bootstrapAdmissionClaimsBySessionToken[sessionToken] else { return false }
        return claim.connectionID == connectionID
            && claim.lifecycleGeneration == lifecycleGeneration
    }

    func isValidBootstrapReplacementCredit(
        _ credit: BootstrapReplacementCredit,
        reservationConnectionID: UUID,
        reservationLifecycleGeneration: UInt64
    ) -> Bool {
        guard credit.sessionToken.isEmpty == false,
              isCurrentLifecycle(reservationLifecycleGeneration),
              isCurrentBootstrapAdmissionClaim(
                  sessionToken: credit.sessionToken,
                  connectionID: reservationConnectionID,
                  lifecycleGeneration: reservationLifecycleGeneration
              ),
              sessionTokenBindingGeneration[credit.sessionToken, default: 0] == credit.tokenBindingGeneration,
              connectionIDBySessionToken[credit.sessionToken] == credit.predecessorConnectionID,
              capabilityTokenByConnection[credit.predecessorConnectionID] == credit.sessionToken,
              !connectionsBeingRemoved.contains(credit.predecessorConnectionID),
              connectionLifecycleGenerationByID[credit.predecessorConnectionID] == credit.predecessorLifecycleGeneration,
              let predecessor = connections[credit.predecessorConnectionID],
              !predecessor.isFilesystemBacked
        else { return false }
        return ObjectIdentifier(predecessor as AnyObject) == credit.predecessorConnectionIdentity
    }

    private func isLiveBootstrapReservation(_ reservation: BootstrapReservation) -> Bool {
        // Expired reservations continue consuming capacity until cleanup atomically removes
        // the reservation, releases its claim, and closes any transferred descriptor.
        reservation.lifecycleGeneration == lifecycleGeneration
    }

    /// Global admission load shared by direct and bootstrap admission.
    /// Registered predecessors and their valid replacement reservations count once.
    /// A prospective bootstrap credit is included only for the pre-reservation capacity check;
    /// the prospective reservation itself is represented by the caller's `< cap` requirement.
    func globalAdmissionLoadSnapshot(
        prospectiveReplacementCredit: BootstrapReplacementCredit? = nil
    ) -> GlobalAdmissionLoadSnapshot {
        let now = Date()
        let liveReservations = bootstrapReservations.values.filter {
            isLiveBootstrapReservation($0)
        }
        var creditedPredecessorsByIdentity: [ObjectIdentifier: UUID] = [:]
        for reservation in liveReservations {
            guard reservation.isCommitting || now.timeIntervalSince(reservation.createdAt) < bootstrapReservationTTL,
                  let credit = reservation.replacementCredit,
                  isValidBootstrapReplacementCredit(
                      credit,
                      reservationConnectionID: reservation.connectionID,
                      reservationLifecycleGeneration: reservation.lifecycleGeneration
                  )
            else { continue }
            creditedPredecessorsByIdentity[credit.predecessorConnectionIdentity] = credit.predecessorConnectionID
        }
        if let prospectiveReplacementCredit,
           let claim = bootstrapAdmissionClaimsBySessionToken[prospectiveReplacementCredit.sessionToken],
           isValidBootstrapReplacementCredit(
               prospectiveReplacementCredit,
               reservationConnectionID: claim.connectionID,
               reservationLifecycleGeneration: claim.lifecycleGeneration
           )
        {
            creditedPredecessorsByIdentity[
                prospectiveReplacementCredit.predecessorConnectionIdentity
            ] = prospectiveReplacementCredit.predecessorConnectionID
        }
        return GlobalAdmissionLoadSnapshot(
            registeredConnectionCount: effectiveRegisteredConnectionCount,
            reservationCount: liveReservations.count,
            creditedPredecessorConnectionIDs: Set(creditedPredecessorsByIdentity.values)
        )
    }

    func effectiveGlobalAdmissionLoad(
        prospectiveReplacementCredit: BootstrapReplacementCredit? = nil
    ) -> Int {
        globalAdmissionLoadSnapshot(
            prospectiveReplacementCredit: prospectiveReplacementCredit
        ).effectiveLoad
    }

    func creditedBootstrapPredecessorConnectionIDs(
        prospectiveReplacementCredit: BootstrapReplacementCredit? = nil
    ) -> Set<UUID> {
        var protectedConnectionIDs = globalAdmissionLoadSnapshot(
            prospectiveReplacementCredit: prospectiveReplacementCredit
        ).creditedPredecessorConnectionIDs
        for claim in bootstrapAdmissionClaimsBySessionToken.values {
            guard let credit = claim.replacementCredit,
                  isValidBootstrapReplacementCredit(
                      credit,
                      reservationConnectionID: claim.connectionID,
                      reservationLifecycleGeneration: claim.lifecycleGeneration
                  )
            else { continue }
            protectedConnectionIDs.insert(credit.predecessorConnectionID)
        }
        return protectedConnectionIDs
    }

    func invalidateBootstrapReplacementCredits(
        sessionToken: String? = nil,
        predecessorConnectionID: UUID? = nil
    ) {
        for claimSessionToken in Array(bootstrapAdmissionClaimsBySessionToken.keys) {
            guard var claim = bootstrapAdmissionClaimsBySessionToken[claimSessionToken],
                  let credit = claim.replacementCredit,
                  sessionToken == nil || credit.sessionToken == sessionToken,
                  predecessorConnectionID == nil || credit.predecessorConnectionID == predecessorConnectionID
            else { continue }
            claim.replacementCredit = nil
            bootstrapAdmissionClaimsBySessionToken[claimSessionToken] = claim
        }
        for reservationID in Array(bootstrapReservations.keys) {
            guard var reservation = bootstrapReservations[reservationID],
                  let credit = reservation.replacementCredit,
                  sessionToken == nil || credit.sessionToken == sessionToken,
                  predecessorConnectionID == nil || credit.predecessorConnectionID == predecessorConnectionID
            else { continue }
            reservation.replacementCredit = nil
            bootstrapReservations[reservationID] = reservation
        }
    }

    func claimBootstrapAdmission(
        sessionToken: String,
        connectionID: UUID,
        lifecycleGeneration: UInt64
    ) -> Bool {
        guard bootstrapAdmissionClaimsBySessionToken[sessionToken] == nil else { return false }
        let replacementCredit = captureBootstrapReplacementCredit(sessionToken: sessionToken)
        bootstrapAdmissionClaimsBySessionToken[sessionToken] = BootstrapAdmissionClaim(
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration,
            replacementCredit: replacementCredit
        )
        return true
    }

    func releaseBootstrapAdmissionClaim(
        sessionToken: String,
        connectionID: UUID,
        lifecycleGeneration: UInt64
    ) {
        guard isCurrentBootstrapAdmissionClaim(
            sessionToken: sessionToken,
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration
        ) else { return }
        invalidateBootstrapReplacementCredits(sessionToken: sessionToken)
        bootstrapAdmissionClaimsBySessionToken.removeValue(forKey: sessionToken)
    }

    /// Reserve a slot for an incoming bootstrap connection (called before returning .accept).
    /// The durable-token claim must already belong to this exact admission.
    func reserveBootstrapSlot(
        connectionID: UUID,
        lifecycleGeneration: UInt64,
        sessionToken: String
    ) -> Bool {
        guard let claim = bootstrapAdmissionClaimsBySessionToken[sessionToken],
              claim.connectionID == connectionID,
              claim.lifecycleGeneration == lifecycleGeneration
        else { return false }
        let validReplacementCredit = claim.replacementCredit.flatMap { credit in
            isValidBootstrapReplacementCredit(
                credit,
                reservationConnectionID: connectionID,
                reservationLifecycleGeneration: lifecycleGeneration
            ) ? credit : nil
        }
        bootstrapReservations[connectionID] = BootstrapReservation(
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration,
            sessionToken: sessionToken,
            createdAt: Date(),
            replacementCredit: validReplacementCredit,
            committingConnection: nil
        )
        return true
    }

    @discardableResult
    func takeBootstrapReservation(
        connectionID: UUID,
        lifecycleGeneration: UInt64
    ) -> BootstrapReservation? {
        guard let reservation = bootstrapReservations[connectionID],
              reservation.lifecycleGeneration == lifecycleGeneration
        else { return nil }
        bootstrapReservations.removeValue(forKey: connectionID)
        releaseBootstrapAdmissionClaim(
            sessionToken: reservation.sessionToken,
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration
        )
        return reservation
    }

    /// Release a bootstrap reservation when an accepted handshake aborts before commit.
    func rollbackBootstrapReservation(connectionID: UUID, lifecycleGeneration: UInt64, reason: String) async {
        let reservation = takeBootstrapReservation(
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration
        )
        if reservation != nil {
            connectionLog("Bootstrap connection \(connectionID) rolled back (\(reason))")
        } else if isRunningState {
            log.warning("rollbackBootstrapReservation: no matching reservation found for \(connectionID) while running (reason=\(reason))")
        } else {
            connectionLog("Bootstrap connection \(connectionID) rollback found no matching reservation after shutdown (\(reason))")
        }
        closeTransferredBootstrapSocket(
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration
        )
        await reservation?.committingConnection?.stop()
    }

    func closeTransferredBootstrapSocket(connectionID: UUID, lifecycleGeneration: UInt64) {
        guard let fd = transferredBootstrapSockets.remove(
            connectionID: connectionID,
            lifecycleGeneration: lifecycleGeneration
        ) else { return }
        closeUnregisteredBootstrapFD(fd)
    }

    func closeUnregisteredBootstrapFD(_ fd: Int32) {
        POSIXDescriptorSupport.shutdownSocketReadWrite(fd)
        Darwin.close(fd)
    }

    /// Clean up expired reservations (safety net for edge cases)
    func cleanupExpiredBootstrapReservations() {
        let now = Date()
        let expired = bootstrapReservations.filter {
            !$0.value.isCommitting
                && now.timeIntervalSince($0.value.createdAt) >= bootstrapReservationTTL
        }
        if !expired.isEmpty {
            let expiredIDs = expired.map(\.key.uuidString).joined(separator: ", ")
            log.warning("Cleaning up \(expired.count) expired bootstrap reservations (indicates a bug or crash): \(expiredIDs)")
            for id in expired.keys {
                guard let reservation = bootstrapReservations.removeValue(forKey: id) else { continue }
                releaseBootstrapAdmissionClaim(
                    sessionToken: reservation.sessionToken,
                    connectionID: id,
                    lifecycleGeneration: reservation.lifecycleGeneration
                )
                closeTransferredBootstrapSocket(
                    connectionID: id,
                    lifecycleGeneration: reservation.lifecycleGeneration
                )
            }
        }
    }

    private func defaultsInt(_ key: String, _ def: Int) -> Int {
        let v = UserDefaults.standard.integer(forKey: key)
        return v > 0 ? v : def
    }

    var maxGlobalConnections: Int {
        #if DEBUG
            if let debugMaxGlobalConnectionsForTesting {
                return debugMaxGlobalConnectionsForTesting
            }
        #endif
        return defaultsInt("mcp.maxGlobalConnections", HostResourceCapacity.baseline.connections)
    }

    var maxConnectionsPerClient: Int {
        #if DEBUG
            if let debugMaxConnectionsPerClientForTesting {
                return debugMaxConnectionsPerClientForTesting
            }
        #endif
        return defaultsInt("mcp.maxConnectionsPerClient", 64)
    }

    private var maxCallsPerConnection: Int {
        defaultsInt("mcp.maxCallsPerConnection", 8)
    }

    var pressureEvictIdleSeconds: Int {
        #if DEBUG
            if let debugPressureEvictIdleSecondsForTesting {
                return debugPressureEvictIdleSecondsForTesting
            }
        #endif
        return defaultsInt("mcp.pressureEvictIdleSeconds", 7200)
    } // 2h
    var connectingTimeoutSeconds: Int {
        defaultsInt("mcp.connectingTimeoutSeconds", 60)
    }

    var preserveOnePerClient: Bool {
        #if DEBUG
            if let debugPreserveOnePerClientForTesting {
                return debugPreserveOnePerClientForTesting
            }
        #endif
        return (UserDefaults.standard.object(forKey: "mcp.preserveOnePerClient") as? Bool) ?? true
    }

    /// 🆕 Task-local keys to expose current routing hints inside tool calls.
    /// Boxed so macOS 14 never runs the miscompiled back-deployed `withValue` fallback (#1039).
    static let currentConnectionIDTaskLocal = BoxedTaskLocal<UUID?>(nil)
    static var currentConnectionID: UUID? {
        currentConnectionIDTaskLocal.get()
    }

    static let currentProgressStateTaskLocal = BoxedTaskLocal<MCPDomainRequestProgressHandle?>(nil)
    static var currentProgressState: MCPDomainRequestProgressHandle? {
        currentProgressStateTaskLocal.get()
    }

    static let currentTabContextHintTaskLocal = BoxedTaskLocal<MCPServerViewModel.TabContextHint?>(nil)
    static var currentTabContextHint: MCPServerViewModel.TabContextHint? {
        currentTabContextHintTaskLocal.get()
    }

    static let currentToolDispatchAuthorizationTaskLocal = MCPToolDispatchContextValues.authorization
    static var currentToolDispatchAuthorization: ToolDispatchAuthorization? {
        currentToolDispatchAuthorizationTaskLocal.get()
    }

    static let currentExplicitWindowRoutingHintTaskLocal = MCPToolDispatchContextValues.explicitWindowHint
    static var currentExplicitWindowRoutingHint: MCPExplicitWindowRoutingHint? {
        currentExplicitWindowRoutingHintTaskLocal.get()
    }

    nonisolated static func explicitWindowRoutingHint(
        connectionID: UUID,
        toolName: String,
        explicitWindowID: Int?,
        authorization: ToolDispatchAuthorization?
    ) -> MCPExplicitWindowRoutingHint? {
        guard let explicitWindowID,
              let authorization,
              authorization.connectionID == connectionID,
              let windowIdentity = authorization.windowIdentity,
              windowIdentity.windowID == explicitWindowID
        else {
            return nil
        }
        return MCPExplicitWindowRoutingHint(
            connectionID: connectionID,
            toolName: toolName,
            windowID: explicitWindowID,
            windowStateIdentity: windowIdentity.windowStateIdentity,
            serverViewModelIdentity: windowIdentity.serverViewModelIdentity,
            provenance: .hiddenWindowArgument
        )
    }

    // ------------------------------------------------------------------

    // MARK: Tool ownership tracking helpers

    /// ------------------------------------------------------------------
    func beginActiveToolScope(
        windowID: Int,
        connectionID: UUID,
        toolName: String,
        scopeID requestedScopeID: UUID? = nil
    ) -> ActiveToolScopeHandle? {
        guard !connectionsBeingRemoved.contains(connectionID) else { return nil }

        let scopeID: UUID
        if let requestedScopeID {
            #if DEBUG
                guard debugAllocatedActiveToolScopeIDsForTesting.insert(requestedScopeID).inserted else { return nil }
            #else
                guard !containsActiveToolScope(scopeID: requestedScopeID) else { return nil }
            #endif
            scopeID = requestedScopeID
        } else {
            var generatedScopeID = UUID()
            while containsActiveToolScope(scopeID: generatedScopeID) {
                generatedScopeID = UUID()
            }
            scopeID = generatedScopeID
        }

        precondition(activeToolScopeSequence < UInt64.max, "Active-tool scope sequence exhausted")
        activeToolScopeSequence += 1
        activeToolScopesByWindow[windowID, default: [:]][scopeID] = ActiveToolScopeRecord(
            connectionID: connectionID,
            toolName: toolName,
            sequence: activeToolScopeSequence
        )
        connectionLog(
            "Tool '\(toolName)' scope \(scopeID) marked for connection \(connectionID) on window \(windowID) (sequence=\(activeToolScopeSequence))"
        )
        dashboardDidChangeHook?()
        return ActiveToolScopeHandle(windowID: windowID, scopeID: scopeID)
    }

    private func containsActiveToolScope(scopeID: UUID) -> Bool {
        activeToolScopesByWindow.values.contains { $0[scopeID] != nil }
    }

    @discardableResult
    func endActiveToolScope(_ handle: ActiveToolScopeHandle) -> Bool {
        guard var scopes = activeToolScopesByWindow[handle.windowID],
              let removed = scopes.removeValue(forKey: handle.scopeID)
        else { return false }

        if scopes.isEmpty {
            activeToolScopesByWindow.removeValue(forKey: handle.windowID)
        } else {
            activeToolScopesByWindow[handle.windowID] = scopes
        }
        connectionLog(
            "Tool '\(removed.toolName)' scope \(handle.scopeID) cleared for connection \(removed.connectionID) on window \(handle.windowID)"
        )
        dashboardDidChangeHook?()
        return true
    }

    @discardableResult
    func removeActiveToolScopes(_ scopeIDsByWindow: [Int: Set<UUID>]) -> Int {
        var removedCount = 0
        for (windowID, scopeIDs) in scopeIDsByWindow {
            guard var scopes = activeToolScopesByWindow[windowID] else { continue }
            for scopeID in scopeIDs where scopes.removeValue(forKey: scopeID) != nil {
                removedCount += 1
            }
            if scopes.isEmpty {
                activeToolScopesByWindow.removeValue(forKey: windowID)
            } else {
                activeToolScopesByWindow[windowID] = scopes
            }
        }
        if removedCount > 0 {
            dashboardDidChangeHook?()
        }
        return removedCount
    }

    @discardableResult
    func removeActiveToolScopesForWindow(_ windowID: Int) -> Int {
        guard let removed = activeToolScopesByWindow.removeValue(forKey: windowID) else { return 0 }
        dashboardDidChangeHook?()
        return removed.count
    }

    func activeToolScopeIDs(ownedBy connectionID: UUID) -> [Int: Set<UUID>] {
        var result: [Int: Set<UUID>] = [:]
        for (windowID, scopes) in activeToolScopesByWindow {
            for (scopeID, scope) in scopes where scope.connectionID == connectionID {
                result[windowID, default: []].insert(scopeID)
            }
        }
        return result
    }

    func hasActiveToolScopes(ownedBy connectionID: UUID) -> Bool {
        activeToolScopesByWindow.values.contains { scopes in
            scopes.values.contains { $0.connectionID == connectionID }
        }
    }

    func preferredActiveToolScope(
        connectionID: UUID,
        assignedWindowID: Int?,
        scopesByWindow: [Int: [UUID: ActiveToolScopeRecord]]
    ) -> ConnectionDashboardActiveToolScope? {
        if let assignedWindowID,
           let assignedScope = scopesByWindow[assignedWindowID]?.values
           .filter({ $0.connectionID == connectionID })
           .max(by: { $0.sequence < $1.sequence })
        {
            return ConnectionDashboardActiveToolScope(
                windowID: assignedWindowID,
                toolName: assignedScope.toolName,
                sequence: assignedScope.sequence
            )
        }

        var newestScope: ConnectionDashboardActiveToolScope?
        for (windowID, scopes) in scopesByWindow {
            for scope in scopes.values where scope.connectionID == connectionID {
                if newestScope == nil || scope.sequence > newestScope!.sequence {
                    newestScope = ConnectionDashboardActiveToolScope(
                        windowID: windowID,
                        toolName: scope.toolName,
                        sequence: scope.sequence
                    )
                }
            }
        }
        return newestScope
    }

    func cancelActiveToolsOwnedByConnection(
        _ connectionID: UUID,
        reason: String
    ) async -> Int {
        // Capture exact scope identities before the MainActor hop. Actor reentrancy may admit
        // newer same-connection scopes while the identity-bound VM cancellation scan runs.
        let capturedScopeIDsByWindow = activeToolScopeIDs(ownedBy: connectionID)
        #if DEBUG
            if let debugBeforeActiveToolCancellationScanForTesting {
                let capturedScopeIDs = capturedScopeIDsByWindow.values
                    .flatMap(\.self)
                    .sorted { $0.uuidString < $1.uuidString }
                await debugBeforeActiveToolCancellationScanForTesting(connectionID, capturedScopeIDs)
            }
        #endif

        var cancelledCount = 0
        var seenOwners: Set<ObjectIdentifier> = []
        let independent = await AppDomainRuntimeComposition.shared.liveIndependentRouteOwners()
        let windowRoutes = MCPRoutingInventory.shared.snapshot.windows.map(\.route)
        for owner in independent + windowRoutes where seenOwners.insert(ObjectIdentifier(owner)).inserted {
            let runtime = owner.toolExecutionRuntime
            let executionIDs = runtime.executionIDs(connectionID: connectionID)
            for id in executionIDs where runtime.cancelToolExecution(executionID: id, reason: reason) {
                cancelledCount += 1
            }
        }

        _ = removeActiveToolScopes(capturedScopeIDsByWindow)
        return cancelledCount
    }

    /// The workspace a call will use because no tab or run decides it, or nil if one does.
    func visibleWorkspaceUsed(byConnection connectionID: UUID, windowID: Int, hasTabHint: Bool) -> UUID? {
        guard !hasTabHint, let window = MCPRoutingInventory.shared.snapshot.window(withID: windowID) else { return nil }
        let bindings = window.route.runRouteBindings
        guard bindings.tabContextByConnectionID[connectionID] == nil,
              bindings.connectionIDToRunID[connectionID] == nil else { return nil }
        return window.workspaceID
    }

    func captureWindowToolDispatchIdentity(
        windowID: Int,
        catalogRegistrationHandle: MCPDomainToolRegistrationHandle,
        modelRouteToken: AgentSessionLinkRunCatalogRouteToken? = nil,
        workspaceID: UUID? = nil
    ) async -> WindowToolDispatchIdentity? {
        guard await AppDomainRuntimeComposition.shared.isActive(catalogRegistrationHandle) else { return nil }
        guard let target = await windowToolDispatchTarget(
            windowID: windowID, catalogRegistrationHandle: catalogRegistrationHandle, isModelRoute: modelRouteToken != nil
        ) else { return nil }
        return WindowToolDispatchIdentity(
            windowID: windowID,
            windowStateIdentity: target.window,
            serverViewModelIdentity: target.server,
            catalogRegistrationHandle: catalogRegistrationHandle,
            modelRouteToken: modelRouteToken,
            workspaceID: workspaceID
        )
    }

    /// The owner a call for this window would reach now, or nil if it's closed, closing or replaced.
    private func windowToolDispatchTarget(
        windowID: Int, catalogRegistrationHandle: MCPDomainToolRegistrationHandle, isModelRoute: Bool
    ) async -> (window: ObjectIdentifier, server: ObjectIdentifier, serverViewModel: ObjectIdentifier?)? {
        switch await AppDomainRuntimeComposition.shared.independentRouteResources(routeID: windowID) {
        case .unavailable: return nil
        case let .available(owner):
            guard !owner.isClosing, owner.catalogHandle == catalogRegistrationHandle else { return nil }
            if windowID > 0 {
                let inventory = MCPRoutingInventory.shared.snapshot
                if let window = isModelRoute ? inventory.agentWindow(withID: windowID) : inventory.window(withID: windowID) {
                    guard !window.isClosing, window.route === owner else { return nil }
                    return (window.windowIdentity, ObjectIdentifier(owner), window.serverIdentity)
                }
            }
            return (ObjectIdentifier(owner), ObjectIdentifier(owner), nil)
        case .unregistered:
            let inventory = MCPRoutingInventory.shared.snapshot
            guard windowID > 0,
                  let window = isModelRoute ? inventory.agentWindow(withID: windowID) : inventory.window(withID: windowID),
                  !window.isClosing else { return nil }
            return (window.windowIdentity, window.serverIdentity, window.serverIdentity)
        }
    }

    func isCurrentWindowToolDispatchIdentity(
        _ identity: WindowToolDispatchIdentity,
        expectedServerViewModelIdentity: ObjectIdentifier? = nil
    ) async -> Bool {
        guard await AppDomainRuntimeComposition.shared.isActive(identity.catalogRegistrationHandle) else { return false }
        if let token = identity.modelRouteToken,
           await cachedModelCatalogRouteToken(connectionID: token.connectionID) != token
        {
            return false
        }
        guard let target = await windowToolDispatchTarget(
            windowID: identity.windowID, catalogRegistrationHandle: identity.catalogRegistrationHandle,
            isModelRoute: identity.modelRouteToken != nil
        ) else { return false }
        return target.window == identity.windowStateIdentity && target.server == identity.serverViewModelIdentity
            && (
                expectedServerViewModelIdentity == nil
                    || expectedServerViewModelIdentity == target.server
                    || expectedServerViewModelIdentity == target.serverViewModel
            )
    }

    func validateToolDispatchAuthorization(
        _ authorization: ToolDispatchAuthorization,
        expectedWindowID: Int,
        expectedServerViewModelIdentity: ObjectIdentifier
    ) async -> Bool {
        guard authorization.connectionID == Self.currentConnectionID,
              isCurrentToolDispatchAuthorization(authorization),
              let windowIdentity = authorization.windowIdentity,
              windowIdentity.windowID == expectedWindowID
        else { return false }
        return await isCurrentWindowToolDispatchIdentity(
            windowIdentity,
            expectedServerViewModelIdentity: expectedServerViewModelIdentity
        )
    }

    func validateToolInvocationContext(
        _ context: ToolInvocationContext,
        expectedWindowID: Int,
        expectedServerViewModelIdentity: ObjectIdentifier
    ) async -> Bool {
        switch context.origin {
        case .trustedLocal:
            return context.dispatchAuthorization == nil
                && (context.metadata.windowID == nil || context.metadata.windowID == expectedWindowID)
        case .network:
            guard let authorization = context.dispatchAuthorization,
                  context.connectionID == authorization.connectionID,
                  context.metadata.invocationID == context.invocationID,
                  isCurrentToolDispatchAuthorization(authorization),
                  let windowIdentity = authorization.windowIdentity,
                  windowIdentity.windowID == expectedWindowID,
                  context.metadata.windowID == expectedWindowID
            else { return false }
            let windowIsCurrent = await isCurrentWindowToolDispatchIdentity(
                windowIdentity,
                expectedServerViewModelIdentity: expectedServerViewModelIdentity
            )
            guard windowIsCurrent else { return false }
            if expectedWindowID > 0 {
                let inventory = MCPRoutingInventory.shared.snapshot
                if let window = inventory.window(withID: expectedWindowID) {
                    guard !window.isClosing else { return false }
                    if let workspaceID = windowIdentity.workspaceID, window.workspaceID != workspaceID {
                        return false
                    }
                    let isRunOrModelRoute = windowIdentity.modelRouteToken != nil
                        || authorization.runRoutingRegistrationID != nil
                        || runIDByConnectionID[authorization.connectionID] != nil
                    if !isRunOrModelRoute, !window.toolsEnabled {
                        return false
                    }
                } else if windowIdentity.windowStateIdentity != windowIdentity.serverViewModelIdentity {
                    return false
                }
            }
            // The catalog check suspends; a disconnect may retire the connection meanwhile.
            return isCurrentToolDispatchAuthorization(authorization)
        }
    }

    func isCurrentToolDispatchAuthorization(
        _ authorization: ToolDispatchAuthorization
    ) -> Bool {
        guard !connectionsBeingRemoved.contains(authorization.connectionID),
              !executionWatchdogTerminalConnections.contains(authorization.connectionID),
              isCurrentLifecycle(authorization.lifecycleGeneration),
              connectionLifecycleGenerationByID[authorization.connectionID] == authorization.lifecycleGeneration,
              let connection = connections[authorization.connectionID]
        else { return false }
        if let receipt = ownedRunRoutingRegistration(for: authorization.connectionID) {
            guard ownsRunRegistration(receipt),
                  authorization.runRoutingRegistrationID == receipt.policyID,
                  runCleanupOwnershipByConnectionID[authorization.connectionID]?.policyID == receipt.policyID
            else { return false }
        } else if authorization.runRoutingRegistrationID != nil {
            return false
        }
        return ObjectIdentifier(connection as AnyObject) == authorization.connectionIdentity
            && isCurrentToolPolicyAdmission(authorization.policyAdmissionToken)
    }

    /// Run `op` while recording this exact active-tool scope for `windowID`.
    /// The exact scope ID is always removed, even if `op` throws or broader cleanup ran first.
    func withWindowToolOwnership<T>(
        windowID: Int,
        connectionID: UUID,
        toolName: String,
        connectionAuthorization: ToolDispatchAuthorization? = nil,
        windowIdentity: WindowToolDispatchIdentity? = nil,
        recordScope: Bool = true,
        _ op: @Sendable () async throws -> T
    ) async throws -> T {
        guard !connectionsBeingRemoved.contains(connectionID),
              connectionAuthorization.map(isCurrentToolDispatchAuthorization) ?? true
        else {
            throw ToolDispatchAdmissionError.connectionTerminal
        }
        if let windowIdentity {
            guard windowIdentity.windowID == windowID,
                  await isCurrentWindowToolDispatchIdentity(windowIdentity)
            else {
                throw ToolDispatchAdmissionError.windowTerminal
            }
            // Compared only before the tool starts, so a later switch can't discard finished work.
            if let workspaceID = windowIdentity.workspaceID,
               MCPRoutingInventory.shared.snapshot.window(withID: windowID)?.workspaceID != workspaceID
            {
                throw ToolDispatchAdmissionError.windowTerminal
            }
        }
        if !recordScope {
            guard !connectionsBeingRemoved.contains(connectionID),
                  connectionAuthorization.map(isCurrentToolDispatchAuthorization) ?? true
            else {
                throw ToolDispatchAdmissionError.connectionTerminal
            }
            return try await op()
        }
        guard !connectionsBeingRemoved.contains(connectionID),
              connectionAuthorization.map(isCurrentToolDispatchAuthorization) ?? true,
              let scope = beginActiveToolScope(
                  windowID: windowID,
                  connectionID: connectionID,
                  toolName: toolName
              )
        else {
            throw ToolDispatchAdmissionError.connectionTerminal
        }
        defer {
            endActiveToolScope(scope)
        }
        return try await op()
    }

    // ------------------------------------------------------------------

    // MARK: Window-selection helpers (called from WindowRoutingService)

    /// ------------------------------------------------------------------
    /// Serializes tab replacement and affinity publication per connection. A failed replacement
    /// never publishes provisional affinity, and a later bind cannot overtake an earlier commit.
    func withValidatedWindowBinding(
        windowID: Int?,
        connectionID: UUID,
        validateBeforeSave: (@Sendable () -> Bool)? = nil,
        operation: @escaping @Sendable () async throws -> Bool
    ) async throws -> Bool {
        guard Self.currentConnectionID == connectionID else {
            throw MCPError.internalError("No matching active connection context")
        }
        let mutex = windowBindingTransactions[connectionID]?.mutex ?? AsyncMutex()
        windowBindingTransactions[connectionID] = (
            mutex, (windowBindingTransactions[connectionID]?.users ?? 0) + 1
        )
        defer {
            if let entry = windowBindingTransactions[connectionID], entry.users > 1 {
                windowBindingTransactions[connectionID] = (mutex, entry.users - 1)
            } else {
                windowBindingTransactions.removeValue(forKey: connectionID)
            }
        }
        return try await mutex.withLock { [self] in
            try await commitValidatedWindowBinding(
                windowID: windowID,
                connectionID: connectionID,
                validateBeforeSave: validateBeforeSave,
                operation: operation
            )
        }
    }

    private func commitValidatedWindowBinding(
        windowID: Int?,
        connectionID: UUID,
        validateBeforeSave: (@Sendable () -> Bool)? = nil,
        operation: @Sendable () async throws -> Bool
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard !connectionsBeingRemoved.contains(connectionID) else {
            throw ToolDispatchAdmissionError.connectionTerminal
        }
        if let validateBeforeSave, !validateBeforeSave() {
            throw MCPError.invalidRequest("Target window routing state changed before saving connection mapping.")
        }
        let changed = try await operation()
        // Re-check routing inventory right before publishing mapping and persisted affinity.
        if let validateBeforeSave, !validateBeforeSave() {
            throw MCPError.invalidRequest("Target window routing state changed before saving connection mapping.")
        }
        // No failure or suspension is allowed between successful replacement and publication.
        if let windowID {
            setConnectionWindowMapping(connectionID, windowID: windowID, schedulePersistence: false)
            if let clientID = clientIdentifier(forConnection: connectionID) {
                // Persistence belongs to the same FIFO, including explicit selection and clear.
                await updateRoutingRecordForConnection(connectionID, clientID: clientID)
            }
        } else {
            clearConnectionWindowMapping(connectionID)
            clearPersistedWindowAffinity(for: connectionID)
        }
        return changed
    }

    #if DEBUG
        func debugWindowBindingMutexForTesting(connectionID: UUID) -> AsyncMutex? {
            windowBindingTransactions[connectionID]?.mutex
        }
    #endif

    func setActiveWindowForCurrentConnection(
        _ windowID: Int,
        validateBeforeSave: (@Sendable () -> Bool)? = nil
    ) async throws {
        guard let connID = Self.currentConnectionID else {
            throw MCPError.internalError("No active connection context")
        }
        _ = try await withValidatedWindowBinding(
            windowID: windowID,
            connectionID: connID,
            validateBeforeSave: validateBeforeSave
        ) { false }
    }

    func clearActiveWindowForCurrentConnection() async throws {
        guard let connID = Self.currentConnectionID else {
            throw MCPError.internalError("No active connection context")
        }
        _ = try await withValidatedWindowBinding(windowID: nil, connectionID: connID) { false }
    }

    func selectedWindow(for connectionID: UUID) -> Int? {
        presentationWindowByConnection[connectionID]
    }

    func setConnectionWindowMapping(
        _ connectionID: UUID,
        windowID: Int,
        schedulePersistence: Bool = true
    ) {
        presentationWindowByConnection[connectionID] = windowID
        resolvedPresentationWindowByConnection[connectionID] = windowID

        // Update per-client memory and persist routing (token-backed only)
        guard let clientID = clientIdentifier(forConnection: connectionID) else { return }

        // Resolve sessionKey - only update in-memory map for token-backed clients
        let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
        if let sessionKey {
            let storageKey = bestStorageKey(for: clientID, in: Array(lastWindowByClientSession.keys))
            lastWindowByClientSession[storageKey, default: [:]][sessionKey] = windowID
        }

        if schedulePersistence {
            Task { [weak self] in
                await self?.updateRoutingRecordForConnection(connectionID, clientID: clientID)
            }
        }
    }

    private func clearConnectionWindowMapping(_ connectionID: UUID) {
        presentationWindowByConnection.removeValue(forKey: connectionID)
        resolvedPresentationWindowByConnection.removeValue(forKey: connectionID)
    }

    private func clearPersistedWindowAffinity(for connectionID: UUID) {
        guard let clientID = clientIdentifier(forConnection: connectionID) else { return }
        guard let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID] else {
            return
        }

        for key in matchingClientKeys(for: clientID, in: Array(lastWindowByClientSession.keys)) {
            if var sessionMap = lastWindowByClientSession[key] {
                sessionMap.removeValue(forKey: sessionKey)
                if sessionMap.isEmpty {
                    lastWindowByClientSession.removeValue(forKey: key)
                } else {
                    lastWindowByClientSession[key] = sessionMap
                }
            }
        }

        var stateChanged = false
        for key in matchingClientKeys(for: clientID, in: Array(routingState.records.keys)) {
            guard var records = routingState.records[key] else { continue }
            var changed = false
            for index in records.indices {
                guard records[index].sessionKey == sessionKey, records[index].lastWindowID != nil else { continue }
                records[index].lastWindowID = nil
                changed = true
            }
            guard changed else { continue }
            routingState.records[key] = records
            stateChanged = true
        }
        guard stateChanged else { return }
        saveRoutingState()
    }

    private func advanceCatalogWatermarkForConnectionPolicyChange(_ connectionID: UUID) {
        guard !connectionsBeingRemoved.contains(connectionID), let runID = runIDByConnectionID[connectionID] else { return }
        advanceRunCatalogCausalWatermark(for: runID)
    }

    func setConnectionRestrictedTools(_ tools: Set<String>?, for connectionID: UUID) {
        if (restrictedToolsByConnection[connectionID] ?? []) != (tools ?? []) {
            advanceCatalogWatermarkForConnectionPolicyChange(connectionID)
            policyGenerationByConnectionID[connectionID, default: 0] &+= 1
        }
        restrictedToolsByConnection[connectionID] = tools
    }

    func setConnectionAdditionalTools(_ tools: Set<String>?, for connectionID: UUID) {
        if (additionalToolsByConnection[connectionID] ?? []) != (tools ?? []) {
            advanceCatalogWatermarkForConnectionPolicyChange(connectionID)
            policyGenerationByConnectionID[connectionID, default: 0] &+= 1
        }
        additionalToolsByConnection[connectionID] = tools
    }

    func setConnectionRunPurpose(_ purpose: MCPRunPurpose?, for connectionID: UUID) {
        if (runPurposeByConnection[connectionID] ?? .unknown) != (purpose ?? .unknown) {
            advanceCatalogWatermarkForConnectionPolicyChange(connectionID)
            policyGenerationByConnectionID[connectionID, default: 0] &+= 1
        }
        runPurposeByConnection[connectionID] = purpose
    }

    func setConnectionRunID(_ runID: UUID?, for connectionID: UUID) {
        if runIDByConnectionID[connectionID] != runID {
            antigravityToolListPacer.dropWaiters(connectionID: connectionID)
            if !connectionsBeingRemoved.contains(connectionID), let previous = runIDByConnectionID[connectionID] {
                advanceRunCatalogCausalWatermark(for: previous)
            }
            if let runID { advanceRunCatalogCausalWatermark(for: runID) }
            policyGenerationByConnectionID[connectionID, default: 0] &+= 1
            runCleanupOwnershipByConnectionID.removeValue(forKey: connectionID)
        }
        runIDByConnectionID[connectionID] = runID
        if runID == nil { runCleanupOwnershipByConnectionID.removeValue(forKey: connectionID) }
    }

    func setConnectionPreassigned(_ preassigned: Bool, for connectionID: UUID) {
        if preassignedConnections.contains(connectionID) != preassigned {
            advanceCatalogWatermarkForConnectionPolicyChange(connectionID)
            policyGenerationByConnectionID[connectionID, default: 0] &+= 1
        }
        if preassigned { preassignedConnections.insert(connectionID) }
        else { preassignedConnections.remove(connectionID) }
    }

    typealias EffectiveConnectionPolicy = (
        restricted: Set<String>, additional: Set<String>, preassigned: Bool,
        purpose: MCPRunPurpose, taskLabelKind: AgentModelCatalog.TaskLabelKind?,
        allowsAgentExternalControlTools: Bool
    )

    struct ToolPolicyAdmissionSnapshot {
        let policy: EffectiveConnectionPolicy
        let token: MCPToolPolicyAdmissionToken?
    }

    /// Capture policy and its fence in one actor turn, before either live-grant lookup.
    /// This fence covers internal management; ordinary file/export calls keep their own
    /// publication contracts. It never grants Domain scope or session-link authority.
    func toolPolicyAdmissionSnapshot(
        connectionID: UUID,
        toolName: String
    ) -> ToolPolicyAdmissionSnapshot? {
        let policy = effectivePolicyState(for: connectionID)
        let requiresPolicyFence = switch MCPDomainToolCatalog.entry(named: toolName)?.capability {
        case .agentSessionAdmin, .agentExternalControl, .agentExploreControl,
             .agentSessionLinkControl, .worktreeManage:
            true
        default:
            false
        }
        guard requiresPolicyFence else { return ToolPolicyAdmissionSnapshot(policy: policy, token: nil) }
        guard let resolution = connectionCallLimiterResolution(for: connectionID),
              isCurrentConnectionCallLimiterResolution(resolution, connectionID: connectionID)
        else { return nil }
        let runID = runIDByConnectionID[connectionID]
        return ToolPolicyAdmissionSnapshot(
            policy: policy,
            token: MCPToolPolicyAdmissionToken(
                connectionID: connectionID,
                connectionIdentity: resolution.connectionIdentity,
                lifecycleGeneration: resolution.lifecycleGeneration,
                policyGeneration: policyGenerationByConnectionID[connectionID, default: 0],
                runID: runID,
                runRoutingAuthorityGeneration: runID.flatMap { runRoutingAuthorityGenerationByRunID[$0] },
                runPolicyRevision: runID.flatMap { runPolicyStateByRunID[$0]?.admissionRevision }
            )
        )
    }

    func isCurrentToolPolicyAdmission(_ token: MCPToolPolicyAdmissionToken?) -> Bool {
        guard let token else { return true }
        guard !connectionsBeingRemoved.contains(token.connectionID),
              !executionWatchdogTerminalConnections.contains(token.connectionID),
              isCurrentLifecycle(token.lifecycleGeneration),
              connectionLifecycleGenerationByID[token.connectionID] == token.lifecycleGeneration,
              let connection = connections[token.connectionID],
              ObjectIdentifier(connection as AnyObject) == token.connectionIdentity,
              policyGenerationByConnectionID[token.connectionID, default: 0] == token.policyGeneration,
              runIDByConnectionID[token.connectionID] == token.runID
        else { return false }
        return token.runID.flatMap { runRoutingAuthorityGenerationByRunID[$0] }
            == token.runRoutingAuthorityGeneration
            && token.runID.flatMap { runPolicyStateByRunID[$0]?.admissionRevision } == token.runPolicyRevision
    }

    func effectivePolicyState(for connectionID: UUID) -> EffectiveConnectionPolicy {
        let restricted = restrictedToolsByConnection[connectionID] ?? []
        let additional = additionalToolsByConnection[connectionID] ?? []
        let preassigned = preassignedConnections.contains(connectionID)
        let purpose = runPurposeByConnection[connectionID] ?? .unknown
        let runState: RunConnectionPolicyState? = {
            guard let runID = runIDByConnectionID[connectionID] else { return nil }
            return runPolicyStateByRunID[runID]
        }()
        let taskLabelKind = runState?.taskLabelKind
        let allowsAgentExternalControlTools = runState?.allowsAgentExternalControlTools ?? false
        return (restricted, additional, preassigned, purpose, taskLabelKind, allowsAgentExternalControlTools)
    }

    /// Live additional grants that are **not** part of any installed run policy.
    ///
    /// `agent_session_link` is advertised and callable while the exact caller Agent session currently
    /// holds at least one active link in either direction. This catalog grant is distinct from outbound
    /// observer authority: list/read/send and observer readiness remain outbound-only, while an
    /// inbound-only endpoint can reach self-scoped and inverse operations. Both facts are recomputed
    /// from the domain link authority on every `tools/list` and `tools/call` rather than cached in
    /// connection policy: link membership changes at user speed and in another window, so a cached
    /// grant would either linger after revocation or lag after an add.
    ///
    /// The caller endpoint is derived from server-owned run routing only (`connection → runID →
    /// installed run policy window/tab → that tab's live binding`), never from tool arguments,
    /// explicit bindings, or hints.
    ///
    /// The routed `(window, tab)` is resolved to the full endpoint incarnation rather than to its
    /// session UUID. The same UUID can be live in two windows at once, so a UUID-scoped grant check
    /// would advertise — and, on the `tools/call` path, admit — `agent_session_link` for an
    /// incarnation the user never granted anything to.
    struct LiveSessionLinkGrantSnapshot: Equatable {
        let routeToken: AgentSessionLinkRunCatalogRouteToken
        /// Catalog reachability only (observation or peer communication). Confers no outbound authority.
        let hasAnyActiveLink: Bool
        /// Kept separate for observer prompt/catalog readiness and outbound operations.
        let hasActiveOutboundLink: Bool
        /// Active bidirectional peer communication reachability.
        var hasActiveCommunication = false
        /// Derived truthful tool surface for `agent_session_link`.
        var derivedToolSurface: AgentSessionLinkToolSurface?
        /// Catalog reachability only; every scope operation re-authorizes at execution.
        var isSessionAdminEligible = false
        var canConfigureOwnWake = false
        /// Activation admission: the session is eligible to activate right now.
        let canBecomeOverseer: Bool
        /// Catalog listing and early call admission. Wider than `canBecomeOverseer`: a session
        /// that is only transiently ineligible keeps the tool so a call returns an actionable
        /// reason instead of the agent silently lacking the tool. Never admits activation.
        var canListBecomeOverseer = false
        let hasActivatedOverseer: Bool

        var additionalGrants: Set<String> {
            var grants: Set<String> = []
            if hasAnyActiveLink || hasActivatedOverseer {
                grants.insert(MCPWindowToolName.agentSessionLink)
            }
            if canListBecomeOverseer {
                grants.insert(MCPWindowToolName.becomeOverseer)
            }
            if isSessionAdminEligible {
                grants.insert(MCPWindowToolName.sessionAdmin)
            }
            if canConfigureOwnWake {
                grants.insert(MCPWindowToolName.selfConfigureWake)
            }
            return grants
        }

        var toolSurface: AgentSessionLinkToolSurface {
            if hasActivatedOverseer { return .full }
            if let derivedToolSurface { return derivedToolSurface }
            return AgentSessionLinkToolSurface(
                hasAnyActiveLink: hasAnyActiveLink,
                hasActiveOutboundLink: hasActiveOutboundLink
            )
        }
    }

    /// One complete read of the caller's live access. Only `changedWhileReading` may be read again:
    /// it says nothing about whether the caller has access.
    private enum SessionLinkGrantRead {
        case snapshot(LiveSessionLinkGrantSnapshot)
        case noAccess
        case changedWhileReading
    }

    func liveSessionLinkGrantSnapshot(
        connectionID: UUID,
        modelOnly: Bool = false,
        startup: MCPStartupCatalog? = nil
    ) async -> LiveSessionLinkGrantSnapshot? {
        guard case let .snapshot(snapshot) = await sessionLinkGrantRead(
            connectionID: connectionID, modelOnly: modelOnly, startup: startup
        ) else { return nil }
        return snapshot
    }

    /// The `tools/call` access check. An unrelated session changing mid-read must not hide a tool this
    /// caller holds, so a disturbed read is repeated in full, at most three reads in all. Access comes
    /// only from one read that finished undisturbed; otherwise the call is refused as before.
    func sessionLinkGrantSnapshotForToolCall(
        connectionID: UUID,
        modelOnly: Bool
    ) async -> LiveSessionLinkGrantSnapshot? {
        for _ in 0 ..< 3 {
            switch await sessionLinkGrantRead(connectionID: connectionID, modelOnly: modelOnly, startup: nil) {
            case let .snapshot(snapshot): return snapshot
            case .noAccess: return nil
            case .changedWhileReading: continue
            }
        }
        return nil
    }

    private func sessionLinkGrantRead(
        connectionID: UUID,
        modelOnly: Bool,
        startup: MCPStartupCatalog?
    ) async -> SessionLinkGrantRead {
        #if DEBUG
            return await AgentSessionLinkCatalogReadScope.isRoleLookupTaskLocal.withValue(true) {
                await readLiveSessionLinkGrantSnapshot(
                    connectionID: connectionID,
                    modelOnly: modelOnly,
                    startup: startup
                )
            }
        #else
            return await readLiveSessionLinkGrantSnapshot(
                connectionID: connectionID,
                modelOnly: modelOnly,
                startup: startup
            )
        #endif
    }

    static func runCatalogScopeOfferExpiry(grantedTo sessionID: UUID) async -> Date? {
        await AgentSessionLinkRuntimeBridge.shared.delegationScopes.catalogOfferExpiresAt(grantedTo: sessionID)
    }

    private func readLiveSessionLinkGrantSnapshot(
        connectionID: UUID,
        modelOnly: Bool,
        startup: MCPStartupCatalog?
    ) async -> SessionLinkGrantRead {
        let advertisementRevision = Self.catalogAdvertisementRevision
        guard let incarnation = runCatalogSocketIncarnation(for: connectionID),
              let runID = runIDByConnectionID[connectionID],
              let runState = runPolicyStateByRunID[runID],
              runState.purpose == .agentModeRun,
              let tabID = runState.tabID else { return .noAccess }
        func currentRoute() async -> AgentSessionLinkRunCatalogRouteToken? {
            if let startup {
                guard !modelOnly, startupCatalog(for: incarnation) === startup else { return nil }
                return startup.route
            }
            if modelOnly { return await cachedModelCatalogRouteToken(connectionID: connectionID) }
            return await authoritativeRunCatalogRouteToken(runID: runID, windowID: runState.windowID, tabID: tabID)
        }
        guard let routeToken = await currentRoute(), routeToken.connectionID == connectionID else { return .noAccess }
        // The bridge's predicates only forward to this exact canonical authority.
        // Read revisions, live route flags, and derived surface in ONE atomic actor turn so
        // synchronous readiness loss can never split `hasActiveCommunication` from `derivedSurface`.
        let linkAuthority = AgentSessionLinkRuntimeBridge.sharedLinkAuthority
        let authoritySnapshot = await linkAuthority.catalogSurfaceSnapshot(for: routeToken.observerEndpoint)
        let hasAnyActiveLink: Bool
        let hasActiveOutboundLink: Bool
        let hasActiveCommunication: Bool
        let derivedSurface: AgentSessionLinkToolSurface?
        let usesDebugEndpointOverrides: Bool
        #if DEBUG
            if debugAnyActiveSessionLinkEndpointsForTesting != nil || debugOutboundSessionLinkEndpointsForTesting != nil {
                usesDebugEndpointOverrides = true
                hasActiveCommunication = authoritySnapshot.hasActiveCommunication
                if let debugAnyActiveSessionLinkEndpointsForTesting {
                    hasAnyActiveLink = debugAnyActiveSessionLinkEndpointsForTesting.contains(routeToken.observerEndpoint)
                } else {
                    hasAnyActiveLink = authoritySnapshot.hasAnyActiveLink
                }
                if let debugOutboundSessionLinkEndpointsForTesting {
                    hasActiveOutboundLink = debugOutboundSessionLinkEndpointsForTesting.contains(routeToken.observerEndpoint)
                } else {
                    hasActiveOutboundLink = authoritySnapshot.hasActiveOutboundLink
                }
                derivedSurface = nil
            } else {
                usesDebugEndpointOverrides = false
                hasActiveCommunication = authoritySnapshot.hasActiveCommunication
                hasAnyActiveLink = authoritySnapshot.hasAnyActiveLink
                hasActiveOutboundLink = authoritySnapshot.hasActiveOutboundLink
                derivedSurface = authoritySnapshot.derivedSurface
            }
        #else
            usesDebugEndpointOverrides = false
            hasActiveCommunication = authoritySnapshot.hasActiveCommunication
            hasAnyActiveLink = authoritySnapshot.hasAnyActiveLink
            hasActiveOutboundLink = authoritySnapshot.hasActiveOutboundLink
            derivedSurface = authoritySnapshot.derivedSurface
        #endif
        // One immutable, request-local sample from the owning actor; never a capability cache.
        // Scope discovery is read-only. Collecting it alongside the other role facts removes
        // an intermediate route fence, not the final fence after all owner reads below.
        let roles = if let startup {
            startup.roles
        } else {
            await MCPCatalogRoleInputs(endpoint: routeToken.observerEndpoint, runID: runID)
        }
        // Still qualify the complete sample against the exact current run/endpoint, bootstrap
        // incarnation, and live atomic authority surface after suspension. A synchronous readiness
        // withdrawal, tab rebind, or activation change must fail closed.
        #if DEBUG
            if let hook = debugBeforeSessionLinkCatalogRevalidationForTesting {
                await hook()
            }
        #endif
        let revalidatedAuthority = await linkAuthority.catalogSurfaceSnapshot(for: routeToken.observerEndpoint)
        let authoritySnapshotMatches: Bool = if usesDebugEndpointOverrides {
            revalidatedAuthority.outboundLinkSetRevision == authoritySnapshot.outboundLinkSetRevision
                && revalidatedAuthority.inboundLinkSetRevision == authoritySnapshot.inboundLinkSetRevision
                && revalidatedAuthority.communicationRevision == authoritySnapshot.communicationRevision
                && revalidatedAuthority.hasActiveCommunication == authoritySnapshot.hasActiveCommunication
        } else if authoritySnapshot.derivedSurface == .full, revalidatedAuthority.derivedSurface == .full {
            // Outbound Manage already exposes the complete `.full` catalog surface; a concurrent
            // peer-communication readiness recovery/suspension does not alter catalog advertisement.
            revalidatedAuthority.outboundLinkSetRevision == authoritySnapshot.outboundLinkSetRevision
                && revalidatedAuthority.inboundLinkSetRevision == authoritySnapshot.inboundLinkSetRevision
                && revalidatedAuthority.hasObservationLink == authoritySnapshot.hasObservationLink
                && revalidatedAuthority.hasActiveOutboundLink == authoritySnapshot.hasActiveOutboundLink
        } else {
            revalidatedAuthority == authoritySnapshot
        }
        guard await currentRoute() == routeToken else { return .noAccess }
        let bootstrapMatches = if startup == nil {
            await AgentSessionLinkRuntimeBridge.shared.overseerBootstrapState(for: routeToken.observerEndpoint) == roles.bootstrapState
        } else {
            true
        }
        // A replaced connection, run, policy or route is final, so it is decided before the facts that
        // another read could settle.
        guard runCatalogSocketIsCurrent(incarnation), runIDByConnectionID[connectionID] == runID,
              runPolicyStateByRunID[runID]?.admissionRevision == runState.admissionRevision,
              pendingPolicyApplicationIDByRunID[runID] == nil, pendingPolicyApplicationIDByConnectionID[connectionID] == nil,
              isCurrentCatalogRouteToken(routeToken)
        else {
            return .noAccess
        }
        guard bootstrapMatches, authoritySnapshotMatches, Self.catalogAdvertisementRevision == advertisementRevision else {
            return .changedWhileReading
        }
        // Global Overseer full access (read above) lists the full oversight surface for every eligible
        // session from its first turn, as if activated; each operation still authorizes when it runs.
        let eligible = runState.taskLabelKind != .explore && roles.bootstrapState != nil
        let transientlyIneligible = runState.taskLabelKind != .explore && roles.bootstrapState == nil && roles.transientRefusal
        let oversightEnabled = roles.oversightEnabled
        let activated = eligible && (roles.bootstrapState?.activation != nil || (roles.globalOverseer && oversightEnabled))
        var snapshot = LiveSessionLinkGrantSnapshot(
            routeToken: routeToken,
            hasAnyActiveLink: hasAnyActiveLink,
            hasActiveOutboundLink: hasActiveOutboundLink,
            hasActiveCommunication: hasActiveCommunication,
            derivedToolSurface: derivedSurface,
            // The targeted bootstrap remains reachable for another exact-target request. It
            // requests consent; activation and existing links never grant scope authority.
            canBecomeOverseer: isEnabledState && oversightEnabled && eligible,
            hasActivatedOverseer: activated
        )
        // Explicit incarnation-local overseer opt-in can request a scope, but grants no scope
        // authority. Keep durable scope eligibility independent of activation retirement.
        snapshot.canListBecomeOverseer = isEnabledState && oversightEnabled && (eligible || transientlyIneligible)
        snapshot.canConfigureOwnWake = roles.canConfigureOwnWake
        // Every session that can become an overseer also sees session_admin from its first turn,
        // so it can request a scope without waiting for a catalog refresh some providers (Codex)
        // never perform mid-thread. Listing grants nothing: each op re-authorizes at execution.
        snapshot.isSessionAdminEligible = snapshot.canListBecomeOverseer
            || roles.holdsLiveScope
            || runState.allowsAgentExternalControlTools
            || hasActiveOutboundLink
            || (activated && oversightEnabled)
        return .snapshot(snapshot)
    }

    func isBecomeOverseerAvailable(connectionID: UUID, endpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
        guard let snapshot = await liveSessionLinkGrantSnapshot(connectionID: connectionID, modelOnly: true) else { return false }
        return snapshot.routeToken.observerEndpoint == endpoint && snapshot.canBecomeOverseer
    }
}
