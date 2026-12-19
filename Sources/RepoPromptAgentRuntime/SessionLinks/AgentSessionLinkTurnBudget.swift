import Foundation
import RepoPromptDomainRuntime
import RepoPromptPersistence

/// Immutable cause bound to a committed automatic-turn debit.
package enum AgentSessionLinkTurnBudgetCause: Equatable, Hashable {
    case directSend(idempotencyKey: String)
    case directSteer(idempotencyKey: String)
    case directCompact(idempotencyKey: String)
    case directRespond(interactionID: UUID)
    case wakeMessage(AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity)
    case wakeAttention(AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity)
    case wakeRoutineStatus(reference: DomainAgentSessionLinkReference, targetSessionID: UUID)
}

/// Committed debit bound to one logical wake claim, send reservation, or interaction.
/// Shared across reentry, provider switch, queued fallback, and accepted recovery without
/// double-charging or substituting a different cause.
package struct AgentSessionLinkTurnBudgetDebit: Equatable, Hashable {
    package let pair: DomainAgentSessionLinkPairKey
    package let logicalDispatchID: String
    package let cause: AgentSessionLinkTurnBudgetCause
    package let committedRevision: Int64
    package let usedAfterDebit: Int
    package let effectiveLimitAtDebit: Int

    package init(
        pair: DomainAgentSessionLinkPairKey,
        logicalDispatchID: String,
        cause: AgentSessionLinkTurnBudgetCause,
        committedRevision: Int64,
        usedAfterDebit: Int,
        effectiveLimitAtDebit: Int
    ) {
        self.pair = pair
        self.logicalDispatchID = logicalDispatchID
        self.cause = cause
        self.committedRevision = committedRevision
        self.usedAfterDebit = usedAfterDebit
        self.effectiveLimitAtDebit = effectiveLimitAtDebit
    }
}

/// Derived hold projection for one pair under the current limit.
package struct AgentSessionLinkTurnBudgetHoldState: Equatable, Hashable {
    package let pair: DomainAgentSessionLinkPairKey
    package let used: Int
    package let limit: Int
    package let revision: Int64

    package init(pair: DomainAgentSessionLinkPairKey, used: Int, limit: Int, revision: Int64) {
        self.pair = pair
        self.used = used
        self.limit = limit
        self.revision = revision
    }

    package var isOnHold: Bool {
        limit > 0 && used >= limit
    }
}

/// Storage seam for per-pair automatic turn usage. Production uses `OverseerContinuityStore`;
/// suppressed tests inject an isolated in-memory counter or spy.
package protocol AgentSessionLinkTurnBudgetBacking: Sendable {
    func ensureTable() throws
    func readUsage(pairs: [DomainAgentSessionLinkPairKey]) throws -> [OverseerTurnUsageRecord]
    func spendTurn(pair: DomainAgentSessionLinkPairKey, limit: Int) throws -> OverseerTurnSpendOutcome
    func resetUsage(forSession sessionID: UUID) throws -> [OverseerTurnUsageRecord]
    func resumeUsage(
        pair: DomainAgentSessionLinkPairKey,
        expectedRevision: Int64,
        expectedUsed: Int,
        limit: Int
    ) throws -> OverseerTurnResumeOutcome
}

package extension DomainAgentSessionLinkPairKey {
    var turnUsagePair: OverseerTurnUsagePair? {
        OverseerTurnUsagePair(lowID, highID)
    }

    func otherSessionID(from sessionID: UUID) -> UUID? {
        if lowID == sessionID { return highID }
        if highID == sessionID { return lowID }
        return nil
    }
}

package extension OverseerTurnUsagePair {
    var domainPairKey: DomainAgentSessionLinkPairKey? {
        DomainAgentSessionLinkPairKey(sessionA, sessionB)
    }
}

/// Production backing backed by the profile-local `OverseerContinuityStore` (`link_turn_usage_v1`).
package final class ProductionAgentSessionLinkTurnBudgetBacking: AgentSessionLinkTurnBudgetBacking {
    private let store: OverseerContinuityStore

    package init(store: OverseerContinuityStore) {
        self.store = store
    }

    package func ensureTable() throws {
        try store.ensureTurnUsageTable()
    }

    package func readUsage(pairs: [DomainAgentSessionLinkPairKey]) throws -> [OverseerTurnUsageRecord] {
        try store.readTurnUsage(pairs: pairs.compactMap(\.turnUsagePair))
    }

    package func spendTurn(pair: DomainAgentSessionLinkPairKey, limit: Int) throws -> OverseerTurnSpendOutcome {
        guard let usagePair = pair.turnUsagePair else {
            throw OverseerContinuityError.invalidTransition
        }
        return try store.spendTurn(pair: usagePair, limit: limit)
    }

    package func resetUsage(forSession sessionID: UUID) throws -> [OverseerTurnUsageRecord] {
        try store.resetTurnUsage(forSession: sessionID)
    }

    package func resumeUsage(
        pair: DomainAgentSessionLinkPairKey,
        expectedRevision: Int64,
        expectedUsed: Int,
        limit: Int
    ) throws -> OverseerTurnResumeOutcome {
        guard let usagePair = pair.turnUsagePair else {
            return .stale(current: nil)
        }
        return try store.resumeTurnUsage(
            pair: usagePair,
            expectedRevision: expectedRevision,
            expectedUsed: expectedUsed,
            limit: limit
        )
    }
}

/// Isolated in-memory backing for persistence-suppressed tests and controlled failure injection.
package final class InMemoryAgentSessionLinkTurnBudgetBacking: AgentSessionLinkTurnBudgetBacking, @unchecked Sendable {
    private let lock = NSLock()
    private var tableCreated = false
    private var rows: [OverseerTurnUsagePair: (used: Int, revision: Int64)] = [:]
    private var deletedSessions: Set<UUID> = []
    private var injectedError: Error?
    private var onAccess: (@Sendable (String) -> Void)?

    package init(onAccess: (@Sendable (String) -> Void)? = nil) {
        self.onAccess = onAccess
    }

    package func setInjectedError(_ error: Error?) {
        lock.withLock { injectedError = error }
    }

    package func markSessionDeleted(_ sessionID: UUID) {
        lock.withLock {
            deletedSessions.insert(sessionID)
            if tableCreated {
                rows = rows.filter { $0.key.sessionA != sessionID && $0.key.sessionB != sessionID }
            }
        }
    }

    package var isTableCreated: Bool {
        lock.withLock { tableCreated }
    }

    package func ensureTable() throws {
        let hook = lock.withLock { onAccess }
        hook?("ensureTable")
        try lock.withLock {
            if let injectedError { throw injectedError }
            tableCreated = true
        }
    }

    package func readUsage(pairs: [DomainAgentSessionLinkPairKey]) throws -> [OverseerTurnUsageRecord] {
        let hook = lock.withLock { onAccess }
        hook?("readUsage")
        return try lock.withLock {
            if let injectedError { throw injectedError }
            guard tableCreated else { return [] }
            var seen = Set<OverseerTurnUsagePair>()
            var result: [OverseerTurnUsageRecord] = []
            for pair in pairs.compactMap(\.turnUsagePair) where seen.insert(pair).inserted {
                if let entry = rows[pair] {
                    result.append(OverseerTurnUsageRecord(pair: pair, used: entry.used, revision: entry.revision))
                }
            }
            return result
        }
    }

    package func spendTurn(pair: DomainAgentSessionLinkPairKey, limit: Int) throws -> OverseerTurnSpendOutcome {
        let hook = lock.withLock { onAccess }
        hook?("spendTurn")
        guard limit > 0, let usagePair = pair.turnUsagePair else {
            throw OverseerContinuityError.invalidTransition
        }
        return try lock.withLock {
            if let injectedError { throw injectedError }
            tableCreated = true
            guard !deletedSessions.contains(usagePair.sessionA), !deletedSessions.contains(usagePair.sessionB) else {
                throw OverseerTurnUsageError.deletedSession
            }
            let current = rows[usagePair] ?? (used: 0, revision: 0)
            guard current.used >= 0, current.revision >= 0 else {
                throw OverseerTurnUsageError.invalidCount
            }
            guard current.used < limit else {
                return .exhausted(OverseerTurnUsageRecord(pair: usagePair, used: current.used, revision: current.revision))
            }
            let next = (used: current.used + 1, revision: current.revision + 1)
            rows[usagePair] = next
            return .debited(OverseerTurnUsageRecord(pair: usagePair, used: next.used, revision: next.revision))
        }
    }

    package func resetUsage(forSession sessionID: UUID) throws -> [OverseerTurnUsageRecord] {
        let hook = lock.withLock { onAccess }
        hook?("resetUsage")
        return try lock.withLock {
            if let injectedError { throw injectedError }
            guard tableCreated else { return [] }
            var updated: [OverseerTurnUsageRecord] = []
            for (pair, entry) in rows where (pair.sessionA == sessionID || pair.sessionB == sessionID) && entry.used > 0 {
                let nextRevision = entry.revision + 1
                rows[pair] = (used: 0, revision: nextRevision)
                updated.append(OverseerTurnUsageRecord(pair: pair, used: 0, revision: nextRevision))
            }
            return updated
        }
    }

    package func resumeUsage(
        pair: DomainAgentSessionLinkPairKey,
        expectedRevision: Int64,
        expectedUsed: Int,
        limit: Int
    ) throws -> OverseerTurnResumeOutcome {
        let hook = lock.withLock { onAccess }
        hook?("resumeUsage")
        guard limit > 0, expectedRevision >= 0, expectedUsed >= 0, let usagePair = pair.turnUsagePair else {
            return .stale(current: nil)
        }
        return try lock.withLock {
            if let injectedError { throw injectedError }
            guard tableCreated else { return .stale(current: nil) }
            guard !deletedSessions.contains(usagePair.sessionA), !deletedSessions.contains(usagePair.sessionB) else {
                throw OverseerTurnUsageError.deletedSession
            }
            guard let current = rows[usagePair] else { return .stale(current: nil) }
            guard current.revision == expectedRevision, current.used == expectedUsed, current.used >= limit else {
                return .stale(current: OverseerTurnUsageRecord(pair: usagePair, used: current.used, revision: current.revision))
            }
            let nextRevision = current.revision + 1
            rows[usagePair] = (used: 0, revision: nextRevision)
            return .resumed(OverseerTurnUsageRecord(pair: usagePair, used: 0, revision: nextRevision))
        }
    }
}

/// Strictly ordered FIFO off-main writer. Callers submit debits, resets, resumes, and reads
/// synchronously onto the serial queue before yielding, so `reset X, reset Y, debit, late X`
/// always linearize in exact submission order.
package final class AgentSessionLinkTurnBudgetWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.repoprompt.agent-session-link.turn-budget", qos: .userInitiated)
    private let backingLock = NSLock()
    private var backing: any AgentSessionLinkTurnBudgetBacking

    package init(backing: any AgentSessionLinkTurnBudgetBacking) {
        self.backing = backing
    }

    package func replaceBacking(_ newBacking: any AgentSessionLinkTurnBudgetBacking) {
        backingLock.withLock { backing = newBacking }
    }

    private func currentBacking() -> any AgentSessionLinkTurnBudgetBacking {
        backingLock.withLock { backing }
    }

    package func submitEnsureTable(completion: (@Sendable (Result<Void, Error>) -> Void)? = nil) {
        let current = currentBacking()
        queue.async {
            let result = Result { try current.ensureTable() }
            completion?(result)
        }
    }

    package func ensureTable() async -> Result<Void, Error> {
        let current = currentBacking()
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Result { try current.ensureTable() })
            }
        }
    }

    package func readUsage(pairs: [DomainAgentSessionLinkPairKey]) async -> Result<[OverseerTurnUsageRecord], Error> {
        let current = currentBacking()
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Result { try current.readUsage(pairs: pairs) })
            }
        }
    }

    package func spendTurn(pair: DomainAgentSessionLinkPairKey, limit: Int) async -> Result<OverseerTurnSpendOutcome, Error> {
        let current = currentBacking()
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Result { try current.spendTurn(pair: pair, limit: limit) })
            }
        }
    }

    /// Synchronously enqueues the reset before returning so any subsequent debit submitted on the
    /// next line is strictly ordered after this reset.
    package func submitResetSession(
        _ sessionID: UUID,
        completion: (@Sendable (Result<[OverseerTurnUsageRecord], Error>) -> Void)? = nil
    ) {
        let current = currentBacking()
        queue.async {
            let result = Result { try current.resetUsage(forSession: sessionID) }
            completion?(result)
        }
    }

    package func resetSession(_ sessionID: UUID) async -> Result<[OverseerTurnUsageRecord], Error> {
        let current = currentBacking()
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Result { try current.resetUsage(forSession: sessionID) })
            }
        }
    }

    package func resumePair(
        pair: DomainAgentSessionLinkPairKey,
        expectedRevision: Int64,
        expectedUsed: Int,
        limit: Int
    ) async -> Result<OverseerTurnResumeOutcome, Error> {
        let current = currentBacking()
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Result {
                    try current.resumeUsage(
                        pair: pair,
                        expectedRevision: expectedRevision,
                        expectedUsed: expectedUsed,
                        limit: limit
                    )
                })
            }
        }
    }

    /// Barrier that waits until all previously submitted operations have executed.
    package func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                continuation.resume()
            }
        }
    }
}

/// Process-local sink invoked synchronously when a one-use retained local-composer submission settles.
package enum AgentSessionLinkTurnBudgetLocalResetSink {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (UUID, UUID) -> Void)?

    @discardableResult
    package static func setHandler(_ newHandler: (@Sendable (UUID, UUID) -> Void)?) -> (@Sendable (UUID, UUID) -> Void)? {
        lock.withLock {
            let previous = handler
            handler = newHandler
            return previous
        }
    }

    package static func notifySettled(sessionID: UUID, token: UUID) {
        let current = lock.withLock { handler }
        current?(sessionID, token)
    }
}
