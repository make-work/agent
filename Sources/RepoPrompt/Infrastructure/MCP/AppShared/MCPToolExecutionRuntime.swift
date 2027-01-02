import Foundation
import os
import RepoPromptInstrumentation
import RepoPromptShared

/// Execution bookkeeping shared by providers and MCP tool dispatch, independent of presentation.
/// Cancellation unregisters tracking immediately, as before; idle is not a durable side-effect drain.
///
/// One lock guards all execution, window/connection/run index, idle-waiter, and wait-scope tables
/// so any thread can start, track, wait on, and end tool calls without touching the main actor.
final class MCPToolExecutionRuntime: @unchecked Sendable {
    private struct UncheckedSendableClosure: @unchecked Sendable {
        let run: () -> Void
    }

    private let scheduleChange: (@Sendable (@escaping @Sendable () -> Void) -> Void)?

    init(scheduleChange: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil) {
        self.scheduleChange = scheduleChange
    }

    /// Tells a window that a call started or ended. A route without a window has none.
    var didChange: (() -> Void)? {
        get { tables.withLockUnchecked { $0.didChange } }
        set { tables.withLockUnchecked { $0.didChange = newValue } }
    }

    #if DEBUG
        var beforeAgentRunWaiterWakeForTesting: (@Sendable (UUID, UUID) async -> Void)? {
            get { tables.withLockUnchecked { $0.beforeAgentRunWaiterWakeForTesting } }
            set { tables.withLockUnchecked { $0.beforeAgentRunWaiterWakeForTesting = newValue } }
        }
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

    func executionIDs(windowID: Int) -> Set<UUID> {
        tables.withLockUnchecked { $0.idsByWindow[windowID] ?? [] }
    }

    #if DEBUG
        func waitScopeCount(parentRunID: UUID) -> Int {
            purgeStaleAgentRunWaitScopes(source: "test-count")
            return tables.withLockUnchecked { tables in
                tables.agentRunWaitScopesByToken.values.count { $0.parentRunID == parentRunID }
            }
        }
    #endif

    /// Token-primary active tool execution tracking. Run ID, connection ID, and window ID are
    /// secondary indexes; executions remain cancellable even when no run resolves.
    private struct ActiveToolExecution {
        let executionID: UUID
        let runID: UUID?
        let owningRunID: UUID?
        let connectionID: UUID?
        let windowID: Int?
        let runRoutingRegistrationID: UUID?
        let toolName: String
        let lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation?
        let startedAt: Date
        let cancel: () -> Void
    }

    typealias WaitPublication = (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)
    typealias WaitPublicationSource = (UUID) -> WaitPublication?

    private struct AgentRunWaitScope {
        let token: UUID
        let parentRunID: UUID
        let childSessionIDs: Set<UUID>
        let startedAt: Date
        let timeoutSeconds: TimeInterval
        let metadata: MCPRequestMetadata
        let exactPublication: WaitPublicationSource?
    }

    private struct Tables {
        var executions: [UUID: ActiveToolExecution] = [:]
        var idsByRun: [UUID: Set<UUID>] = [:]
        var idsByConnection: [UUID: Set<UUID>] = [:]
        var idsByWindow: [Int: Set<UUID>] = [:]
        /// Cumulative count of tool executions that have ended (success/error/cancel) per run.
        /// Used by the Claude steering interrupt safety gate to verify that the provider stream
        /// has acknowledged all locally-completed tool results before sending an interrupt.
        var endedCountByRun: [UUID: Int] = [:]
        /// Continuations parked by `awaitNoActiveToolExecutions` waiting for a runID to have zero
        /// in-flight tool executions. Keyed by runID → waiterID → continuation. A run without
        /// executions has none: its last call takes them along when it ends.
        var idleWaitersByRun: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
        var agentRunWaitScopesByToken: [UUID: AgentRunWaitScope] = [:]
        var childAgentRunWaitCountsByParentRunID: [UUID: [UUID: Int]] = [:]
        var didChange: (() -> Void)?
        #if DEBUG
            var beforeAgentRunWaiterWakeForTesting: (@Sendable (UUID, UUID) async -> Void)?
        #endif

        mutating func add(_ execution: ActiveToolExecution) {
            executions[execution.executionID] = execution
            if let runID = execution.runID {
                idsByRun[runID, default: []].insert(execution.executionID)
            }
            if let connectionID = execution.connectionID {
                idsByConnection[connectionID, default: []].insert(execution.executionID)
            }
            if let windowID = execution.windowID {
                idsByWindow[windowID, default: []].insert(execution.executionID)
            }
        }

        /// `idleWaiters` is set when this was its run's last call. They leave together with it, so
        /// that nobody who waits for a later call is released by this one.
        mutating func remove(_ id: UUID, countAsEnded: Bool) -> (execution: ActiveToolExecution, idleWaiters: [CheckedContinuation<Void, Never>]?)? {
            guard let execution = executions.removeValue(forKey: id) else { return nil }
            if let connectionID = execution.connectionID {
                idsByConnection[connectionID]?.remove(id)
                if idsByConnection[connectionID]?.isEmpty == true {
                    idsByConnection[connectionID] = nil
                }
            }
            if let windowID = execution.windowID {
                idsByWindow[windowID]?.remove(id)
                if idsByWindow[windowID]?.isEmpty == true {
                    idsByWindow[windowID] = nil
                }
            }
            guard let runID = execution.runID else { return (execution, nil) }
            idsByRun[runID]?.remove(id)
            if countAsEnded {
                endedCountByRun[runID, default: 0] += 1
            }
            guard idsByRun[runID]?.isEmpty == true else { return (execution, nil) }
            idsByRun[runID] = nil
            return (execution, idleWaitersByRun.removeValue(forKey: runID).map { Array($0.values) } ?? [])
        }

        mutating func takeIdleWaiter(_ waiterID: UUID, runID: UUID) -> CheckedContinuation<Void, Never>? {
            defer {
                if idleWaitersByRun[runID]?.isEmpty == true {
                    idleWaitersByRun[runID] = nil
                }
            }
            return idleWaitersByRun[runID]?.removeValue(forKey: waiterID)
        }

        mutating func decrementWaitScope(_ scope: AgentRunWaitScope) {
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

        mutating func purgeStaleWaitScopes(now: Date, graceSeconds: TimeInterval) -> [AgentRunWaitScope] {
            let staleTokens = agentRunWaitScopesByToken.compactMap { token, scope -> UUID? in
                let maxAge = scope.timeoutSeconds + graceSeconds
                return now.timeIntervalSince(scope.startedAt) > maxAge ? token : nil
            }
            var removed: [AgentRunWaitScope] = []
            for token in staleTokens {
                guard let scope = agentRunWaitScopesByToken.removeValue(forKey: token) else { continue }
                decrementWaitScope(scope)
                removed.append(scope)
            }
            return removed
        }

        func debugChildWaits(for parentRunID: UUID) -> String {
            let counts = childAgentRunWaitCountsByParentRunID[parentRunID] ?? [:]
            guard !counts.isEmpty else { return "none" }
            return counts
                .map { "\($0.key.uuidString.prefix(8)):\($0.value)" }
                .sorted()
                .joined(separator: ",")
        }
    }

    private let tables = OSAllocatedUnfairLock(uncheckedState: Tables())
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

    @discardableResult
    func cancelActiveToolsForWindow(windowID: Int, reason: String? = nil) -> Int {
        let executionIDs = tables.withLockUnchecked { $0.idsByWindow[windowID] ?? [] }
        var cancelledCount = 0
        for executionID in executionIDs {
            if cancelToolExecution(executionID: executionID, reason: reason) {
                cancelledCount += 1
            }
        }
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
            if cancelToolExecution(executionID: executionID, reason: reason) {
                count += 1
            }
        }
    }

    func registerToolExecution(
        executionID: UUID,
        runID: UUID?,
        owningRunID: UUID? = nil,
        connectionID: UUID?,
        windowID: Int? = nil,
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
            windowID: windowID,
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
        if let scheduleChange {
            let box = UncheckedSendableClosure(run: didChange)
            scheduleChange { box.run() }
        } else {
            didChange()
        }
    }

    func toolEndedCount(runID: UUID) -> Int {
        tables.withLockUnchecked { $0.endedCountByRun[runID] ?? 0 }
    }

    func hasActiveToolExecutions(runID: UUID) -> Bool {
        tables.withLockUnchecked { $0.idsByRun[runID] != nil }
    }

    func hasActiveChildAgentRunWaits(runID: UUID) -> Bool {
        purgeStaleAgentRunWaitScopes(source: "liveness-query")
        let snapshot: (active: Bool, scopeCount: Int, oldestAge: TimeInterval, counts: String) = tables.withLockUnchecked { tables in
            let active = !(tables.childAgentRunWaitCountsByParentRunID[runID]?.isEmpty ?? true)
            guard active else { return (false, 0, 0, "none") }
            let scopes = tables.agentRunWaitScopesByToken.values.filter { $0.parentRunID == runID }
            let oldestAge = scopes.map { Date().timeIntervalSince($0.startedAt) }.max() ?? 0
            return (true, scopes.count, oldestAge, tables.debugChildWaits(for: runID))
        }
        if snapshot.active {
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope liveness parentRunID=\(runID) scopes=\(snapshot.scopeCount) oldestAge=\(snapshot.oldestAge) counts=\(snapshot.counts)")
        }
        return snapshot.active
    }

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
                if !isParked {
                    continuation.resume()
                }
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

    func endAgentRunWaitScope(_ token: UUID, completion: AgentRunWaitScopeCompletion) {
        let ended: (scope: AgentRunWaitScope, remaining: String)? = tables.withLockUnchecked { tables in
            guard let scope = tables.agentRunWaitScopesByToken.removeValue(forKey: token) else { return nil }
            tables.decrementWaitScope(scope)
            return (scope, tables.debugChildWaits(for: scope.parentRunID))
        }
        guard let ended else {
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope end ignored missing token=\(token) reason=\(completion.reason.rawValue)")
            return
        }
        let scope = ended.scope
        let elapsed = Date().timeIntervalSince(scope.startedAt)
        steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope end parentRunID=\(scope.parentRunID) token=\(token) elapsed=\(elapsed) reason=\(completion.reason.rawValue) result=\(completion.result ?? "none") winner=\(completion.winnerSessionID?.uuidString ?? "none") pending=\(completion.pendingSessionIDs.map(\.uuidString).sorted().joined(separator: ",")) childSessions=\(scope.childSessionIDs.map(\.uuidString).sorted().joined(separator: ",")) remaining=\(ended.remaining)")
    }

    func purgeStaleAgentRunWaitScopes(now: Date = Date(), source: String) {
        let removed = tables.withLockUnchecked {
            $0.purgeStaleWaitScopes(now: now, graceSeconds: agentRunWaitScopeStaleGraceSeconds)
        }
        for scope in removed {
            let elapsed = now.timeIntervalSince(scope.startedAt)
            steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope stale purge source=\(source) parentRunID=\(scope.parentRunID) token=\(scope.token) elapsed=\(elapsed) timeout=\(scope.timeoutSeconds) childSessions=\(scope.childSessionIDs.map(\.uuidString).sorted().joined(separator: ","))")
        }
    }

    func wakeAgentRunWaitersOwnedByActiveRun(
        runID: UUID,
        source: String,
        steeringMessage: String? = nil,
        steeringOriginRunID: () -> UUID? = { nil },
        isolation _: isolated (any Actor)? = #isolation,
        publicationForSessionID: (UUID) -> (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)?
    ) async {
        let sessionIDs: Set<UUID> = tables.withLockUnchecked {
            Set($0.childAgentRunWaitCountsByParentRunID[runID]?.keys.map(\.self) ?? [])
        }
        guard !sessionIDs.isEmpty else {
            steeringDebugLog("[AgentRunSteeringWake] parent wake found no child agent_run waiters source=\(source) parentRunID=\(runID) active=\(debugActiveTools(for: runID))")
            return
        }
        steeringDebugLog("[AgentRunSteeringWake] parent wake child agent_run waiters source=\(source) parentRunID=\(runID) childSessions=\(sessionIDs.map(\.uuidString).sorted().joined(separator: ",")) active=\(debugActiveTools(for: runID))")
        for sessionID in sessionIDs {
            let matchingScopes = tables.withLockUnchecked { tables in
                tables.agentRunWaitScopesByToken.values.filter {
                    $0.parentRunID == runID && $0.childSessionIDs.contains(sessionID)
                }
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
                if let hook = beforeAgentRunWaiterWakeForTesting {
                    await hook(runID, sessionID)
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

    /// False when this run waits for children and not one of them can still be woken.
    func canWakeAgentRunWaiters(
        runID: UUID, publicationForSessionID: (UUID) -> (snapshot: AgentRunMCPSnapshot, cursor: AgentRunSessionStore.WaitCursor)?
    ) -> Bool {
        let scopes = tables.withLockUnchecked { $0.agentRunWaitScopesByToken.values.filter { $0.parentRunID == runID } }
        return scopes.isEmpty || scopes.contains { scope in
            scope.childSessionIDs.contains { sessionID in
                if let exact = scope.exactPublication { return exact(sessionID) != nil }
                return publicationForSessionID(sessionID) != nil
            }
        }
    }

    func wakeAndDrainAgentRunWaitersOwnedByActiveRun(
        runID: UUID,
        source: String,
        steeringMessage: String? = nil,
        timeoutSeconds: TimeInterval,
        steeringOriginRunID: () -> UUID? = { nil },
        isolation: isolated (any Actor)? = #isolation,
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
                isolation: isolation,
                publicationForSessionID: publicationForSessionID
            )

            guard hasActiveChildAgentRunWaits(runID: runID) else {
                steeringDebugLog("[AgentRunSteeringWake] parent drain completed source=\(source) parentRunID=\(runID)")
                return true
            }
            guard timeoutSeconds > 0, Date() < deadline else {
                let remaining = tables.withLockUnchecked { $0.debugChildWaits(for: runID) }
                steeringDebugLog("[AgentRunSteeringWake] parent drain timed out source=\(source) parentRunID=\(runID) timeout=\(timeoutSeconds) remaining=\(remaining)")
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
        let counts: String = tables.withLockUnchecked { tables in
            tables.agentRunWaitScopesByToken[token] = scope
            for sessionID in sessionIDs {
                tables.childAgentRunWaitCountsByParentRunID[parentRunID, default: [:]][sessionID, default: 0] += 1
            }
            return tables.debugChildWaits(for: parentRunID)
        }
        steeringDebugLog("[AgentRunSteeringWake] agent_run wait scope begin parentRunID=\(parentRunID) token=\(token) timeout=\(timeoutSeconds) childSessions=\(sessionIDs.map(\.uuidString).sorted().joined(separator: ",")) counts=\(counts)")
        return AgentRunWaitScopeRegistration(token: token, parentRunID: parentRunID)
    }

    /// The existing exactly-once cleanup claim and execution owner survive presentation loss.
    /// Completion still removes steering bookkeeping, not a durable side-effect barrier.
    func makeCompletionHandler(
        executionID: UUID,
        toolName: String,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        didFinish: (@Sendable () async -> Void)? = nil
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
            unregisterToolExecution(executionID: executionID)
            await didFinish?()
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
