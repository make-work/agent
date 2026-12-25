import Foundation
import os
import RepoPromptInstrumentation
import RepoPromptShared

/// Execution bookkeeping shared by providers and MCP tool dispatch, independent of presentation.
/// Cancellation unregisters tracking immediately, as before; idle is not a durable side-effect drain.
///
/// Any thread can start and end a call. Only Agent runs wait here for each other or for their tools
/// to end, and that part stays on the main actor.
final class MCPToolExecutionRuntime: @unchecked Sendable {
    /// Tells a window that a call started or ended. A route without a window has none.
    var didChange: (@MainActor () -> Void)? {
        get { tables.withLockUnchecked { $0.didChange } }
        set { tables.withLockUnchecked { $0.didChange = newValue } }
    }

    #if DEBUG
        @MainActor var beforeAgentRunWaiterWakeForTesting: (@MainActor @Sendable (UUID, UUID) async -> Void)?
    #endif

    private static let enableSteeringDebugLogging = false

    private func steeringDebugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard Self.enableSteeringDebugLogging else { return }
            print(message())
        #endif
    }

    var activeExecutionCount: Int {
        tables.withLockUnchecked { $0.executions.count }
    }

    func containsExecution(_ id: UUID) -> Bool {
        tables.withLockUnchecked { $0.executions[id] != nil }
    }

    func executionIDs(connectionID: UUID) -> Set<UUID> {
        tables.withLockUnchecked { $0.idsByConnection[connectionID] ?? [] }
    }

    #if DEBUG
        @MainActor
        func waitScopeCount(parentRunID: UUID) -> Int {
            purgeStaleAgentRunWaitScopes(source: "test-count")
            return agentRunWaitScopesByToken.values.count { $0.parentRunID == parentRunID }
        }
    #endif

    /// Token-primary active tool execution tracking. Run ID is a secondary index;
    /// executions remain connection-owned and cancellable even when no run resolves.
    private struct ActiveToolExecution {
        let executionID: UUID
        let runID: UUID?
        let owningRunID: UUID?
        let connectionID: UUID?
        let runRoutingRegistrationID: UUID?
        let toolName: String
        let lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation?
        let startedAt: Date
        let cancel: () -> Void
    }

    private struct Tables {
        var executions: [UUID: ActiveToolExecution] = [:]
        var idsByRun: [UUID: Set<UUID>] = [:]
        var idsByConnection: [UUID: Set<UUID>] = [:]
        /// Cumulative count of tool executions that have ended (success/error/cancel) per run.
        /// Used by the Claude steering interrupt safety gate to verify that the provider stream
        /// has acknowledged all locally-completed tool results before sending an interrupt.
        var endedCountByRun: [UUID: Int] = [:]
        /// Continuations parked by `awaitNoActiveToolExecutions` waiting for a runID to have zero
        /// in-flight tool executions. Keyed by runID → waiterID → continuation. A run without
        /// executions has none: its last call takes them along when it ends.
        var idleWaitersByRun: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
        var didChange: (@MainActor () -> Void)?

        mutating func add(_ execution: ActiveToolExecution) {
            executions[execution.executionID] = execution
            if let runID = execution.runID { idsByRun[runID, default: []].insert(execution.executionID) }
            if let connectionID = execution.connectionID {
                idsByConnection[connectionID, default: []].insert(execution.executionID)
            }
        }

        /// `idleWaiters` is set when this was its run's last call. They leave together with it, so
        /// that nobody who waits for a later call is released by this one.
        mutating func remove(_ id: UUID, countAsEnded: Bool) -> (execution: ActiveToolExecution, idleWaiters: [CheckedContinuation<Void, Never>]?)? {
            guard let execution = executions.removeValue(forKey: id) else { return nil }
            if let connectionID = execution.connectionID {
                idsByConnection[connectionID]?.remove(id)
                if idsByConnection[connectionID]?.isEmpty == true { idsByConnection[connectionID] = nil }
            }
            guard let runID = execution.runID else { return (execution, nil) }
            idsByRun[runID]?.remove(id)
            if countAsEnded { endedCountByRun[runID, default: 0] += 1 }
            guard idsByRun[runID]?.isEmpty == true else { return (execution, nil) }
            idsByRun[runID] = nil
            return (execution, idleWaitersByRun.removeValue(forKey: runID).map { Array($0.values) } ?? [])
        }

        mutating func takeIdleWaiter(_ waiterID: UUID, runID: UUID) -> CheckedContinuation<Void, Never>? {
            defer { if idleWaitersByRun[runID]?.isEmpty == true { idleWaitersByRun[runID] = nil } }
            return idleWaitersByRun[runID]?.removeValue(forKey: waiterID)
        }
    }

    private let tables = OSAllocatedUnfairLock(uncheckedState: Tables())

    typealias WaitPublication = (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)
    typealias WaitPublicationSource = @MainActor (UUID) -> WaitPublication?

    @MainActor
    private struct AgentRunWaitScope {
        let token: UUID
        let parentRunID: UUID
        let childSessionIDs: Set<UUID>
        let startedAt: Date
        let timeoutSeconds: TimeInterval
        let metadata: MCPRequestMetadata
        let exactPublication: WaitPublicationSource?
    }

    @MainActor
    private var agentRunWaitScopesByToken: [UUID: AgentRunWaitScope] = [:]
    @MainActor
    private var childAgentRunWaitCountsByParentRunID: [UUID: [UUID: Int]] = [:]
    private let agentRunWaitScopeStaleGraceSeconds: TimeInterval = 60

    private func debugActiveTools(for runID: UUID) -> String {
        let active = tables.withLockUnchecked { tables in
            (tables.idsByRun[runID] ?? []).compactMap { tables.executions[$0] }
        }
        guard !active.isEmpty else { return "none" }
        return active
            .map { "\($0.toolName)#\(String($0.executionID.uuidString.prefix(8)))" }
            .sorted()
            .joined(separator: ",")
    }

    @discardableResult
    func cancelActiveToolsForRun(runID: UUID, reason: String? = nil) -> Int {
        let executionIDs = tables.withLockUnchecked { $0.idsByRun[runID] ?? [] }
        var cancelledCount = 0
        for executionID in executionIDs {
            if cancelToolExecution(executionID: executionID, reason: reason) {
                cancelledCount += 1
            }
        }
        tables.withLockUnchecked { $0.endedCountByRun[runID] = nil }
        return cancelledCount
    }

    /// Retiring a policy may cancel only executions dispatched by that original registration.
    /// Preserve successor executions and do not reset the shared run-wide completion counters.
    /// Matches against `owningRunID` rather than the optional steering idle-index `runID`, so
    /// external control-plane tools left out of the run index still cancel
    /// when their originating registration is retired.
    @discardableResult
    func cancelActiveTools(ownedBy receipt: MCPRunRoutingCleanupReceipt, reason: String?) -> Int {
        guard receipt.routeOwner?.toolExecutionRuntime === self else { return 0 }
        let executionIDs = tables.withLockUnchecked { tables in
            tables.executions.values
                .filter { $0.owningRunID == receipt.runID && $0.runRoutingRegistrationID == receipt.policyID }
                .map(\.executionID)
        }
        return executionIDs.reduce(into: 0) { count, executionID in
            if cancelToolExecution(executionID: executionID, reason: reason) { count += 1 }
        }
    }

    func registerToolExecution(
        executionID: UUID,
        runID: UUID?,
        owningRunID: UUID? = nil,
        connectionID: UUID?,
        toolName: String,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        runRoutingRegistrationID: UUID? = nil,
        cancel: @escaping () -> Void
    ) {
        let execution = ActiveToolExecution(
            executionID: executionID,
            runID: runID,
            owningRunID: owningRunID ?? runID,
            connectionID: connectionID,
            runRoutingRegistrationID: runRoutingRegistrationID,
            toolName: toolName,
            lifecycleCorrelation: lifecycleCorrelation,
            startedAt: Date(),
            cancel: cancel
        )
        tables.withLockUnchecked { $0.add(execution) }
        if let runID {
            steeringDebugLog("[AgentRunSteeringWake] MCP tool register runID=\(runID) executionID=\(executionID) tool=\(toolName) active=\(debugActiveTools(for: runID))")
        }
        notifyChange()
    }

    func unregisterToolExecution(
        executionID: UUID,
        countAsEnded: Bool = true
    ) {
        if !endToolExecution(executionID, countAsEnded: countAsEnded, stop: { _ in }) {
            steeringDebugLog("[AgentRunSteeringWake] MCP tool unregister ignored missing executionID=\(executionID)")
        }
    }

    /// `stop` runs once, before anyone who waits for the run's last call goes on.
    private func endToolExecution(_ executionID: UUID, countAsEnded: Bool, stop: (ActiveToolExecution) -> Void) -> Bool {
        guard let ended = tables.withLockUnchecked({ $0.remove(executionID, countAsEnded: countAsEnded) }) else { return false }
        let execution = ended.execution
        stop(execution)
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.MCPRunTool.unregister,
            correlation: execution.lifecycleCorrelation,
            EditFlowPerf.Dimensions(toolName: execution.toolName)
        )
        if let runID = execution.runID {
            steeringDebugLog("[AgentRunSteeringWake] MCP tool unregister runID=\(runID) executionID=\(executionID) tool=\(execution.toolName) remaining=\(debugActiveTools(for: runID)) endedCount=\(toolEndedCount(runID: runID))")
        }
        if let waiters = ended.idleWaiters {
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPRunTool.idleWaitersResumed,
                correlation: execution.lifecycleCorrelation,
                EditFlowPerf.Dimensions(waiterCount: waiters.count)
            )
            waiters.forEach { $0.resume() }
        }
        notifyChange()
        return true
    }

    private func notifyChange() {
        guard let didChange else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { didChange() }
        } else {
            Task { @MainActor in didChange() }
        }
    }

    func toolEndedCount(runID: UUID) -> Int {
        tables.withLockUnchecked { $0.endedCountByRun[runID] ?? 0 }
    }

    func hasActiveToolExecutions(runID: UUID) -> Bool {
        tables.withLockUnchecked { $0.idsByRun[runID] != nil }
    }

    @MainActor
    func hasActiveChildAgentRunWaits(runID: UUID) -> Bool {
        purgeStaleAgentRunWaitScopes(source: "liveness-query")
        let active = !(childAgentRunWaitCountsByParentRunID[runID]?.isEmpty ?? true)
        if active {
            let scopes = agentRunWaitScopesByToken.values.filter { $0.parentRunID == runID }
            let oldestAge = scopes.map { Date().timeIntervalSince($0.startedAt) }.max() ?? 0
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope liveness parentRunID=\(runID) scopes=\(scopes.count) oldestAge=\(oldestAge) counts=\(debugChildAgentRunWaits(for: runID))")
        }
        return active
    }

    @MainActor
    func awaitNoActiveToolExecutions(runID: UUID) async throws {
        try Task.checkCancellation()
        guard hasActiveToolExecutions(runID: runID) else {
            steeringDebugLog("[AgentRunSteeringWake] MCP idle wait fast-idle runID=\(runID)")
            return
        }
        steeringDebugLog("[AgentRunSteeringWake] MCP idle wait blocking runID=\(runID) active=\(debugActiveTools(for: runID))")

        let waiterID = UUID()

        // Use withTaskCancellationHandler so that Task.cancel() from the
        // outside (e.g., user cancels the run) will promptly resume us.
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Check again under the lock: the run's tools may have ended since the check above.
                let isParked = tables.withLockUnchecked { tables in
                    guard !Task.isCancelled, tables.idsByRun[runID] != nil else { return false }
                    tables.idleWaitersByRun[runID, default: [:]][waiterID] = continuation
                    return true
                }
                if !isParked { continuation.resume() }
            }
        } onCancel: {
            // Unblock the wait so that CancellationError propagates.
            tables.withLockUnchecked { $0.takeIdleWaiter(waiterID, runID: runID) }?.resume()
        }

        // After resuming, respect cooperative cancellation
        try Task.checkCancellation()
        steeringDebugLog("[AgentRunSteeringWake] MCP idle wait completed runID=\(runID) waiterID=\(waiterID)")
    }

    @discardableResult
    func cancelToolExecution(executionID: UUID, reason: String?) -> Bool {
        endToolExecution(executionID, countAsEnded: true) { $0.cancel() }
    }

    @MainActor
    func endAgentRunWaitScope(_ token: UUID, completion: AgentRunWaitScopeCompletion) {
        guard let scope = agentRunWaitScopesByToken.removeValue(forKey: token) else {
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope end ignored missing token=\(token) reason=\(completion.reason.rawValue)")
            return
        }
        decrementAgentRunWaitScope(scope)
        let elapsed = Date().timeIntervalSince(scope.startedAt)
        steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope end parentRunID=\(scope.parentRunID) token=\(token) elapsed=\(elapsed) reason=\(completion.reason.rawValue) result=\(completion.result ?? "none") winner=\(completion.winnerSessionID?.uuidString ?? "none") pending=\(completion.pendingSessionIDs.map(\.uuidString).sorted().joined(separator: ",")) childSessions=\(scope.childSessionIDs.map(\.uuidString).sorted().joined(separator: ",")) remaining=\(debugChildAgentRunWaits(for: scope.parentRunID))")
    }

    @MainActor
    private func decrementAgentRunWaitScope(_ scope: AgentRunWaitScope) {
        for sessionID in scope.childSessionIDs {
            let existing = childAgentRunWaitCountsByParentRunID[scope.parentRunID]?[sessionID] ?? 0
            if existing <= 1 {
                childAgentRunWaitCountsByParentRunID[scope.parentRunID]?.removeValue(forKey: sessionID)
            } else {
                childAgentRunWaitCountsByParentRunID[scope.parentRunID]?[sessionID] = existing - 1
            }
        }
        if childAgentRunWaitCountsByParentRunID[scope.parentRunID]?.isEmpty == true {
            childAgentRunWaitCountsByParentRunID.removeValue(forKey: scope.parentRunID)
        }
    }

    @MainActor
    func purgeStaleAgentRunWaitScopes(now: Date = Date(), source: String) {
        let staleTokens = agentRunWaitScopesByToken.compactMap { token, scope -> UUID? in
            let maxAge = scope.timeoutSeconds + agentRunWaitScopeStaleGraceSeconds
            return now.timeIntervalSince(scope.startedAt) > maxAge ? token : nil
        }
        for token in staleTokens {
            guard let scope = agentRunWaitScopesByToken.removeValue(forKey: token) else { continue }
            decrementAgentRunWaitScope(scope)
            let elapsed = now.timeIntervalSince(scope.startedAt)
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope stale purge source=\(source) parentRunID=\(scope.parentRunID) token=\(token) elapsed=\(elapsed) timeout=\(scope.timeoutSeconds) childSessions=\(scope.childSessionIDs.map(\.uuidString).sorted().joined(separator: ","))")
        }
    }

    @MainActor
    private func debugChildAgentRunWaits(for parentRunID: UUID) -> String {
        let counts = childAgentRunWaitCountsByParentRunID[parentRunID] ?? [:]
        guard !counts.isEmpty else { return "none" }
        return counts
            .map { "\($0.key.uuidString.prefix(8)):\($0.value)" }
            .sorted()
            .joined(separator: ",")
    }

    @MainActor
    func wakeAgentRunWaitersOwnedByActiveRun(
        runID: UUID,
        source: String,
        steeringMessage: String? = nil,
        steeringOriginRunID: () -> UUID? = { nil },
        publicationForSessionID: (UUID) -> (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)?
    ) async {
        let sessionIDs = Set(childAgentRunWaitCountsByParentRunID[runID]?.keys.map(\.self) ?? [])
        guard !sessionIDs.isEmpty else {
            steeringDebugLog("[AgentRunSteeringWake] parent wake found no child agent_run waiters source=\(source) parentRunID=\(runID) active=\(debugActiveTools(for: runID))")
            return
        }
        steeringDebugLog("[AgentRunSteeringWake] parent wake child agent_run waiters source=\(source) parentRunID=\(runID) childSessions=\(sessionIDs.map(\.uuidString).sorted().joined(separator: ",")) active=\(debugActiveTools(for: runID))")
        for sessionID in sessionIDs {
            let matchingScopes = agentRunWaitScopesByToken.values.filter {
                $0.parentRunID == runID && $0.childSessionIDs.contains(sessionID)
            }
            // Independent children may live on different routes. Use only their admitted
            // publication sources. A displaced exact source cannot fall back to a tab lookup.
            var publications = matchingScopes.compactMap { $0.exactPublication?(sessionID) }
            if matchingScopes.contains(where: { $0.exactPublication == nil }), let legacy = publicationForSessionID(sessionID) {
                publications.append(legacy)
            }
            guard !publications.isEmpty else {
                steeringDebugLog("[AgentRunSteeringWake] parent wake skipped missing child snapshot source=\(source) parentRunID=\(runID) childSessionID=\(sessionID)")
                continue
            }
            #if DEBUG
                if let beforeAgentRunWaiterWakeForTesting {
                    await beforeAgentRunWaiterWakeForTesting(runID, sessionID)
                }
            #endif
            var woken: Set<AgentRunSessionStore.WaitCursor> = []
            for publication in publications where woken.insert(publication.cursor).inserted {
                await AgentRunSessionStore.wakeCurrentWaiters(
                    publication.snapshot,
                    cursor: publication.cursor,
                    reason: .steeringRequested,
                    steeringMessage: steeringMessage,
                    steeringOriginRunID: steeringOriginRunID()
                )
            }
        }
        await Task.yield()
        steeringDebugLog("[AgentRunSteeringWake] parent wake yielded source=\(source) parentRunID=\(runID)")
    }

    @MainActor
    func wakeAndDrainAgentRunWaitersOwnedByActiveRun(
        runID: UUID,
        source: String,
        steeringMessage: String? = nil,
        timeoutSeconds: TimeInterval,
        steeringOriginRunID: () -> UUID? = { nil },
        publicationForSessionID: (UUID) -> (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)?
    ) async -> Bool {
        guard hasActiveChildAgentRunWaits(runID: runID) else {
            steeringDebugLog("[AgentRunSteeringWake] parent drain fast-idle source=\(source) parentRunID=\(runID)")
            return true
        }

        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        while true {
            await wakeAgentRunWaitersOwnedByActiveRun(
                runID: runID,
                source: source,
                steeringMessage: steeringMessage,
                steeringOriginRunID: steeringOriginRunID,
                publicationForSessionID: publicationForSessionID
            )

            guard hasActiveChildAgentRunWaits(runID: runID) else {
                steeringDebugLog("[AgentRunSteeringWake] parent drain completed source=\(source) parentRunID=\(runID)")
                return true
            }
            guard timeoutSeconds > 0, Date() < deadline else {
                steeringDebugLog("[AgentRunSteeringWake] parent drain timed out source=\(source) parentRunID=\(runID) timeout=\(timeoutSeconds) remaining=\(debugChildAgentRunWaits(for: runID))")
                return false
            }

            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                steeringDebugLog("[AgentRunSteeringWake] parent drain cancelled source=\(source) parentRunID=\(runID)")
                return false
            }
        }
    }

    @MainActor
    func beginAgentRunWaitScope(
        parentRunID: UUID,
        metadata: MCPRequestMetadata,
        sessionIDs: Set<UUID>,
        timeoutSeconds: TimeInterval,
        exactPublication: WaitPublicationSource? = nil
    ) -> AgentRunWaitScopeRegistration {
        let token = UUID()
        // The caller already froze its resolved wait; stale-scope purging must age against that
        // same value rather than a preference that can change mid-wait.
        let scope = AgentRunWaitScope(
            token: token,
            parentRunID: parentRunID,
            childSessionIDs: sessionIDs,
            startedAt: Date(),
            timeoutSeconds: timeoutSeconds,
            metadata: metadata,
            exactPublication: exactPublication
        )
        agentRunWaitScopesByToken[token] = scope
        for sessionID in sessionIDs {
            childAgentRunWaitCountsByParentRunID[parentRunID, default: [:]][sessionID, default: 0] += 1
        }
        steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope begin parentRunID=\(parentRunID) token=\(token) timeout=\(timeoutSeconds) childSessions=\(sessionIDs.map(\.uuidString).sorted().joined(separator: ",")) counts=\(debugChildAgentRunWaits(for: parentRunID))")
        return AgentRunWaitScopeRegistration(token: token, parentRunID: parentRunID)
    }

    /// The existing exactly-once cleanup claim and execution owner survive presentation loss.
    /// Completion still removes steering bookkeeping, not a durable side-effect barrier.
    func makeCompletionHandler(
        executionID: UUID,
        toolName: String,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        didFinish: (@MainActor @Sendable () -> Void)? = nil
    ) -> @Sendable (String) async -> Void {
        let cleanupClaim = MCPRunToolCleanupClaim()
        return { [self] outcome in
            guard cleanupClaim.claim() else { return }
            let cleanupState = EditFlowPerf.begin(
                EditFlowPerf.Stage.MCPToolCall.runToolCompletionCleanup,
                EditFlowPerf.Dimensions(toolName: toolName)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPRunTool.cleanupScheduled,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(toolName: toolName, outcome: outcome)
            )
            if let didFinish {
                await MainActor.run {
                    self.unregisterToolExecution(executionID: executionID)
                    didFinish()
                }
            } else {
                self.unregisterToolExecution(executionID: executionID)
            }
            EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.runToolCompletionCleanup, cleanupState)
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPRunTool.cleanupEnded,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(toolName: toolName, outcome: outcome)
            )
        }
    }
}

private final class MCPRunToolCleanupClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
