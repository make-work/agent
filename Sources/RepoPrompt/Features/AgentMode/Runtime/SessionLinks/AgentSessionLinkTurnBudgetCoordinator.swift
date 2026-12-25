import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptSettingsCore

/// Process-wide owner of the optional per-pair automatic turn limit (`automaticLinkTurnLimit`).
///
/// Hard invariants:
/// - When `automaticLinkTurnLimit == 0` (the default), every entry point returns immediately before
///   touching the serial writer or backing store: zero DB open, zero table creation, zero reads,
///   zero debits, zero resets, zero holds.
/// - Debits, resets, resumes, and table creation serialize synchronously into one FIFO off-main
///   writer before yielding, so `reset X, reset Y, debit, late X` linearize in submission order.
/// - Stale callbacks never overwrite newer revisions and never reinstate a hold once disabled.
@AgentSessionActor
final class AgentSessionLinkTurnBudgetCoordinator {
    enum SpendOutcome: Equatable {
        case unlimited
        case debited(AgentSessionLinkTurnBudgetDebit)
        case exhausted
        case deletedSession
        case unavailable
    }

    enum PreCutoffCapacityOutcome: Equatable {
        case available
        case exhausted
        case unavailable
    }

    enum ResumeOutcome: Equatable {
        case resumed
        case stale
        case disabled
        case unavailable
    }

    static let warningID = "oversight.turnBudget.unavailable"
    static let warningMessage =
        "Automatic turn limit storage is unavailable. Automatic cross-session turns are paused until the storage issue is resolved or the limit is set to 0 in Settings."
    static let resetFailedWarningMessage =
        "Your message was sent, but RepoPrompt could not reset automatic turn usage on disk. The last committed counts remain in effect."

    private let customSettings: GlobalSettingsStore?
    private func currentAutomaticLinkTurnLimit() -> Int {
        (customSettings?.sessionSettings() ?? GlobalSettingsStore.sharedSessionSettings()).automaticLinkTurnLimit
    }
    private let writer: AgentSessionLinkTurnBudgetWriter
    private var settingsCancellable: AnyCancellable?
    private weak var bridge: AgentSessionLinkRuntimeBridge?

    private var usageByPair: [DomainAgentSessionLinkPairKey: OverseerTurnUsageRecord] = [:]
    private var loadedPairs: Set<DomainAgentSessionLinkPairKey> = []
    private var consumedLocalResetTokens: Set<UUID> = []
    private var policyGeneration: UInt64 = 0
    private var previousEffectiveLimit: Int
    private nonisolated let cachedEffectiveLimitLock: OSAllocatedUnfairLock<Int>
    private(set) var storageUnavailableDiagnostic: String?

    #if DEBUG
        var test_beforeSpend: (@AgentSessionActor (DomainAgentSessionLinkPairKey) async -> Void)?
        var test_afterSpendBeforeReturn: (@AgentSessionActor (DomainAgentSessionLinkPairKey) async -> Void)?
        var test_onStorageRecovered: (@AgentSessionActor () -> Void)?
    #endif

    init(
        bridge: AgentSessionLinkRuntimeBridge? = nil,
        settings: GlobalSettingsStore? = nil,
        backing: (any AgentSessionLinkTurnBudgetBacking)? = nil
    ) {
        self.bridge = bridge
        self.customSettings = settings
        let initialBacking: any AgentSessionLinkTurnBudgetBacking = backing ?? InMemoryAgentSessionLinkTurnBudgetBacking()
        writer = AgentSessionLinkTurnBudgetWriter(backing: initialBacking)
        let initialLimit = (settings?.sessionSettings() ?? GlobalSettingsStore.sharedSessionSettings()).automaticLinkTurnLimit
        previousEffectiveLimit = initialLimit
        cachedEffectiveLimitLock = OSAllocatedUnfairLock(initialState: initialLimit)
        let coordinator = self
        Task { [weak coordinator] in
            let tokenID = await MainActor.run { [weak coordinator] () -> UUID in
                let resolvedSettings = settings ?? .shared
                let sub = resolvedSettings.automaticLinkTurnLimitChanges.sink { [weak coordinator] newLimit in
                    guard let coordinator else { return }
                    coordinator.cachedEffectiveLimitLock.withLock { $0 = newLimit }
                    Task { @AgentSessionActor [weak coordinator] in
                        coordinator?.handlePolicyChanged(newLimit: newLimit)
                    }
                }
                return W25MainActorCancellables.retain(sub)
            }
            guard let coordinator else {
                W25MainActorCancellables.cancel(tokenID)
                return
            }
            coordinator.settingsCancellable = AnyCancellable { W25MainActorCancellables.cancel(tokenID) }
        }
    }

    func bind(bridge: AgentSessionLinkRuntimeBridge) {
        self.bridge = bridge
        AgentSessionLinkTurnBudgetLocalResetSink.setHandler { [weak self] sessionID, token in
            Task { @AgentSessionActor [weak self] in
                self?.handleLocalComposerSettled(sessionID: sessionID, token: token)
            }
        }
    }

    /// Configures production SQLite backing or isolated in-memory backing to match durable oversight
    /// persistence mode. Never opens SQLite when `effectiveLimit() == 0`.
    func configurePersistence(mode: AgentSessionOversightPersistenceMode, locations: OverseerContinuityLocations? = nil) {
        if mode.performsProductionFileIO {
            let resolved = locations ?? OverseerContinuityRepository.production()
            let store = OverseerContinuityStore(databaseURL: resolved.databaseURL, profile: resolved.profile)
            writer.replaceBacking(ProductionAgentSessionLinkTurnBudgetBacking(store: store))
        } else {
            writer.replaceBacking(InMemoryAgentSessionLinkTurnBudgetBacking())
        }
        usageByPair.removeAll()
        loadedPairs.removeAll()
        storageUnavailableDiagnostic = nil
        bootstrapForEnabledLimitIfNeeded()
    }

    /// Transactionally ensures `link_turn_usage_v1` ONLY on enabled startup (limit > 0).
    /// No-op when limit is off (0).
    func bootstrapForEnabledLimitIfNeeded() {
        let limit = effectiveLimit()
        guard limit > 0 else { return }
        let capturedGeneration = policyGeneration
        writer.submitEnsureTable { [weak self] result in
            Task { @AgentSessionActor [weak self] in
                guard let self, policyGeneration == capturedGeneration, effectiveLimit() > 0 else { return }
                switch result {
                case .success:
                    clearStorageWarning()
                case .failure:
                    recordStorageUnavailable(Self.warningMessage)
                }
            }
        }
    }

    // MARK: - Policy & Derived Hold State

    /// Lock-backed mirror of the effective turn limit, readable from any thread without hopping
    /// onto the coordinator's actor.
    nonisolated var cachedEffectiveLimit: Int {
        cachedEffectiveLimitLock.withLock { $0 }
    }

    func effectiveLimit() -> Int {
        let limit = currentAutomaticLinkTurnLimit()
        cachedEffectiveLimitLock.withLock { $0 = limit }
        if limit != previousEffectiveLimit {
            handlePolicyChanged(newLimit: limit)
        }
        return limit
    }

    var isEnabled: Bool {
        effectiveLimit() > 0
    }

    var isStorageUnavailable: Bool {
        effectiveLimit() > 0 && storageUnavailableDiagnostic != nil
    }

    /// Fast, non-I/O check against the derived in-memory cache. Always returns `false` while off.
    func isKnownHeld(pair: DomainAgentSessionLinkPairKey) -> Bool {
        let limit = effectiveLimit()
        guard limit > 0 else { return false }
        return (usageByPair[pair]?.used ?? 0) >= limit
    }

    func isKnownHeld(sessionA: UUID, sessionB: UUID) -> Bool {
        guard let pair = DomainAgentSessionLinkPairKey(sessionA, sessionB) else { return false }
        return isKnownHeld(pair: pair)
    }

    func cachedHoldState(for pair: DomainAgentSessionLinkPairKey) -> AgentSessionLinkTurnBudgetHoldState? {
        let limit = effectiveLimit()
        guard limit > 0, let record = usageByPair[pair], record.used >= limit else { return nil }
        return AgentSessionLinkTurnBudgetHoldState(
            pair: pair,
            used: record.used,
            limit: limit,
            revision: record.revision
        )
    }

    /// Returns derived holds for one visible endpoint's live peers, performing an indexed read
    /// ONLY for pairs not yet loaded since enablement/relaunch. Zero I/O when limit is off;
    /// never creates rows from a read.
    func holdsForEndpoint(
        sessionID: UUID,
        peerSessionIDs: [UUID]
    ) async -> [UUID: AgentSessionLinkTurnBudgetHoldState] {
        let limit = effectiveLimit()
        guard limit > 0, !peerSessionIDs.isEmpty else { return [:] }
        var pairsByPeer: [UUID: DomainAgentSessionLinkPairKey] = [:]
        var missingPairs: [DomainAgentSessionLinkPairKey] = []
        for peerID in peerSessionIDs {
            guard let pair = DomainAgentSessionLinkPairKey(sessionID, peerID) else { continue }
            pairsByPeer[peerID] = pair
            if !loadedPairs.contains(pair) {
                missingPairs.append(pair)
            }
        }
        if !missingPairs.isEmpty {
            let capturedGeneration = policyGeneration
            let pendingRead = writer.submitReadUsage(pairs: missingPairs)
            let result = await pendingRead.value()
            guard effectiveLimit() > 0 else { return [:] }
            switch result {
            case let .success(records):
                clearStorageWarning(reevaluateIfRecovered: true)
                if policyGeneration == capturedGeneration || effectiveLimit() > 0 {
                    for pair in missingPairs {
                        loadedPairs.insert(pair)
                    }
                    mergeRecordsMonotonically(records)
                }
            case .failure:
                recordStorageUnavailable(Self.warningMessage)
            }
        }
        let currentLimit = effectiveLimit()
        guard currentLimit > 0 else { return [:] }
        var holds: [UUID: AgentSessionLinkTurnBudgetHoldState] = [:]
        for (peerID, pair) in pairsByPeer {
            if let record = usageByPair[pair], record.used >= currentLimit {
                holds[peerID] = AgentSessionLinkTurnBudgetHoldState(
                    pair: pair,
                    used: record.used,
                    limit: currentLimit,
                    revision: record.revision
                )
            }
        }
        return holds
    }

    // MARK: - Spend & Pre-Cutoff Check

    /// Non-mutating capacity probe for `when_sendable` BEFORE crossing its cancellation cutoff.
    /// Zero work when limit is off; never creates usage rows.
    func checkCapacityBeforeCutoff(pair: DomainAgentSessionLinkPairKey) async -> PreCutoffCapacityOutcome {
        let initialLimit = effectiveLimit()
        guard initialLimit > 0 else { return .available }
        let priorRevision = usageByPair[pair]?.revision
        let pendingRead = writer.submitReadUsage(pairs: [pair])
        let result = await pendingRead.value()
        let currentLimit = effectiveLimit()
        guard currentLimit > 0 else { return .available }
        switch result {
        case let .success(records):
            clearStorageWarning(reevaluateIfRecovered: true)
            loadedPairs.insert(pair)
            if records.isEmpty {
                if usageByPair[pair]?.revision == priorRevision {
                    usageByPair.removeValue(forKey: pair)
                }
            } else {
                mergeRecordsMonotonically(records)
            }
            let used = usageByPair[pair]?.used ?? 0
            if used >= currentLimit {
                notifyPairHoldStateChanged(pair)
                return .exhausted
            }
            return .available
        case .failure:
            recordStorageUnavailable(Self.warningMessage)
            notifyPairHoldStateChanged(pair)
            return .unavailable
        }
    }

    /// Atomically debits one automatic turn for `pair` under the current positive limit.
    /// Returns `.unlimited` immediately with zero writer/backing access when limit is off.
    func spendTurn(
        pair: DomainAgentSessionLinkPairKey,
        logicalDispatchID: String,
        cause: AgentSessionLinkTurnBudgetCause,
        onDebitedBeforeRecovery: (@AgentSessionActor (AgentSessionLinkTurnBudgetDebit) -> Void)? = nil
    ) async -> SpendOutcome {
        let limit = effectiveLimit()
        guard limit > 0 else { return .unlimited }
        #if DEBUG
            if let hook = test_beforeSpend {
                await hook(pair)
            }
            var attemptLimit = effectiveLimit()
            guard attemptLimit > 0 else { return .unlimited }
        #else
            var attemptLimit = limit
        #endif
        // Retry if the user raised the limit while this spend was in flight so a stale cached
        // exhaustion under the lower limit is never returned when the raised limit permits it.
        while true {
            // Enqueue synchronously onto the serial writer BEFORE yielding so any subsequent
            // synchronous local-composer reset on MainActor is strictly ordered after this spend.
            let pendingSpend = writer.submitSpendTurn(pair: pair, limit: attemptLimit)
            let result = await pendingSpend.value()
            #if DEBUG
                if let hook = test_afterSpendBeforeReturn {
                    await hook(pair)
                }
            #endif
            let postLimit = effectiveLimit()
            switch result {
            case let .success(.debited(record)):
                loadedPairs.insert(pair)
                mergeRecordsMonotonically([record])
                let debit = AgentSessionLinkTurnBudgetDebit(
                    pair: pair,
                    logicalDispatchID: logicalDispatchID,
                    cause: cause,
                    committedRevision: record.revision,
                    usedAfterDebit: record.used,
                    effectiveLimitAtDebit: attemptLimit
                )
                // Bind debit proof onto any preparing wake BEFORE storage-recovery republication
                // so a synchronous passive snapshot refresh cannot cancel the just-paid sole payer.
                onDebitedBeforeRecovery?(debit)
                if postLimit > 0 {
                    clearStorageWarning(reevaluateIfRecovered: true)
                    if record.used >= postLimit {
                        notifyPairHoldStateChanged(pair)
                    }
                }
                return .debited(debit)
            case let .success(.exhausted(record)):
                loadedPairs.insert(pair)
                mergeRecordsMonotonically([record])
                // If the user disabled the limit while this spend was in flight, never publish a hold
                // or block the turn.
                guard postLimit > 0 else {
                    clearStorageWarning()
                    return .unlimited
                }
                clearStorageWarning(reevaluateIfRecovered: true)
                if postLimit > attemptLimit, record.used < postLimit {
                    attemptLimit = postLimit
                    continue
                }
                if record.used >= postLimit {
                    notifyPairHoldStateChanged(pair)
                }
                return .exhausted
            case let .failure(error):
                if let usageError = error as? OverseerTurnUsageError, usageError == .deletedSession {
                    usageByPair.removeValue(forKey: pair)
                    loadedPairs.remove(pair)
                    return .deletedSession
                }
                guard postLimit > 0 else {
                    clearStorageWarning()
                    return .unlimited
                }
                recordStorageUnavailable(Self.warningMessage)
                notifyPairHoldStateChanged(pair)
                return .unavailable
            }
        }
    }

    // MARK: - Local Reset & Resume

    /// Invoked synchronously on MainActor when a one-use retained local-composer submission settles.
    /// Zero work when limit is off. Submits the indexed reset synchronously into the ordered FIFO
    /// writer before yielding so any subsequent debit is strictly ordered after it.
    func handleLocalComposerSettled(sessionID: UUID, token: UUID) {
        guard effectiveLimit() > 0 else { return }
        guard consumedLocalResetTokens.insert(token).inserted else { return }
        if consumedLocalResetTokens.count > 4096 {
            consumedLocalResetTokens.removeAll(keepingCapacity: true)
            consumedLocalResetTokens.insert(token)
        }
        writer.submitResetSession(sessionID) { [weak self] result in
            Task { @AgentSessionActor [weak self] in
                guard let self else { return }
                switch result {
                case let .success(updatedRecords):
                    guard !updatedRecords.isEmpty else {
                        if effectiveLimit() > 0 {
                            clearStorageWarning(reevaluateIfRecovered: true)
                        }
                        return
                    }
                    mergeRecordsMonotonically(updatedRecords)
                    guard effectiveLimit() > 0 else { return }
                    let recoveredStorage = clearStorageWarning()
                    let affectedPairs = updatedRecords.compactMap(\.pair.domainPairKey)
                    let affectedSessions = Set(affectedPairs.flatMap { [$0.lowID, $0.highID] })
                    reevaluateAfterCapacityRestored(pairs: Set(affectedPairs), sessions: affectedSessions)
                    if recoveredStorage {
                        bridge?.handleTurnBudgetStorageRecovered()
                    }
                case .failure:
                    guard effectiveLimit() > 0 else { return }
                    recordStorageUnavailable(Self.resetFailedWarningMessage)
                }
            }
        }
    }

    /// One-click Resume from either endpoint's inspector row. Compares current pair, displayed
    /// revision, and held count before resetting just that pair and reevaluating pending work once.
    func resumePair(
        pair: DomainAgentSessionLinkPairKey,
        expectedRevision: Int64,
        expectedUsed: Int
    ) async -> ResumeOutcome {
        let limit = effectiveLimit()
        guard limit > 0 else {
            notifyPairHoldStateChanged(pair)
            return .disabled
        }
        let pendingResume = writer.submitResumePair(
            pair: pair,
            expectedRevision: expectedRevision,
            expectedUsed: expectedUsed,
            limit: limit
        )
        let result = await pendingResume.value()
        let postLimit = effectiveLimit()
        switch result {
        case let .success(.resumed(record)):
            loadedPairs.insert(pair)
            mergeRecordsMonotonically([record])
            let recoveredStorage = clearStorageWarning()
            reevaluateAfterCapacityRestored(pairs: [pair], sessions: [pair.lowID, pair.highID])
            if recoveredStorage, postLimit > 0 {
                bridge?.handleTurnBudgetStorageRecovered()
            }
            return .resumed
        case let .success(.stale(current)):
            loadedPairs.insert(pair)
            if let current {
                mergeRecordsMonotonically([current])
            } else {
                usageByPair.removeValue(forKey: pair)
            }
            if postLimit > 0 {
                clearStorageWarning(reevaluateIfRecovered: true)
            }
            notifyPairHoldStateChanged(pair)
            return .stale
        case let .failure(error):
            // Deleted-session refusal is pair-local, NEVER a global storage outage.
            if let usageError = error as? OverseerTurnUsageError, usageError == .deletedSession {
                usageByPair.removeValue(forKey: pair)
                loadedPairs.remove(pair)
                notifyPairHoldStateChanged(pair)
                return .stale
            }
            if postLimit > 0 {
                recordStorageUnavailable(Self.warningMessage)
                notifyPairHoldStateChanged(pair)
            }
            return .unavailable
        }
    }

    /// Clears cached usage for a durably deleted session (storage cleanup ran inside the existing
    /// deletion transaction if a compatible table already existed).
    func noteSessionDeleted(_ sessionID: UUID) {
        usageByPair = usageByPair.filter { $0.key.lowID != sessionID && $0.key.highID != sessionID }
        loadedPairs = loadedPairs.filter { $0.lowID != sessionID && $0.highID != sessionID }
    }

    // MARK: - Live Policy Changes

    func handlePolicyChanged(newLimit: Int) {
        cachedEffectiveLimitLock.withLock { $0 = newLimit }
        guard newLimit != previousEffectiveLimit else { return }
        let previous = previousEffectiveLimit
        previousEffectiveLimit = newLimit
        policyGeneration &+= 1
        let capturedGeneration = policyGeneration

        guard newLimit > 0 else {
            clearStorageWarning()
            // Disabling removes holds immediately and reevaluates affected pending/held work
            // without walking all saved links or touching the usage database.
            reevaluateLiveSessionsAfterPolicyChange(newLimit: 0, previousLimit: previous)
            return
        }

        // Enabling (0 -> N) creates `link_turn_usage_v1` transactionally.
        if previous == 0 {
            loadedPairs.removeAll()
            writer.submitEnsureTable { [weak self] result in
                Task { @AgentSessionActor [weak self] in
                    guard let self, policyGeneration == capturedGeneration, effectiveLimit() > 0 else { return }
                    switch result {
                    case .success:
                        clearStorageWarning()
                    case .failure:
                        recordStorageUnavailable(Self.warningMessage)
                    }
                    refreshLivePairsForPolicyChange(
                        capturedGeneration: capturedGeneration,
                        newLimit: newLimit,
                        previousLimit: previous
                    )
                }
            }
            return
        }

        refreshLivePairsForPolicyChange(
            capturedGeneration: capturedGeneration,
            newLimit: newLimit,
            previousLimit: previous
        )
    }

    private func refreshLivePairsForPolicyChange(
        capturedGeneration: UInt64,
        newLimit: Int,
        previousLimit: Int
    ) {
        let activePairs = bridge?.activeTurnBudgetLivePairs() ?? []
        let missing = activePairs.filter { !loadedPairs.contains($0) }
        guard !missing.isEmpty else {
            reevaluateLiveSessionsAfterPolicyChange(newLimit: newLimit, previousLimit: previousLimit)
            return
        }
        Task { @AgentSessionActor [weak self] in
            guard let self else { return }
            let pendingRead = writer.submitReadUsage(pairs: Array(missing))
            let result = await pendingRead.value()
            guard policyGeneration == capturedGeneration, effectiveLimit() == newLimit else { return }
            var recoveredFromWarning = false
            switch result {
            case let .success(records):
                recoveredFromWarning = clearStorageWarning()
                for pair in missing {
                    loadedPairs.insert(pair)
                }
                mergeRecordsMonotonically(records)
            case .failure:
                recordStorageUnavailable(Self.warningMessage)
            }
            reevaluateLiveSessionsAfterPolicyChange(
                newLimit: newLimit,
                previousLimit: previousLimit,
                recoveredFromStorageWarning: recoveredFromWarning
            )
        }
    }

    private func reevaluateLiveSessionsAfterPolicyChange(
        newLimit: Int,
        previousLimit: Int,
        recoveredFromStorageWarning: Bool = false
    ) {
        bridge?.handleTurnBudgetPolicyChanged(
            newLimit: newLimit,
            previousLimit: previousLimit,
            recoveredFromStorageWarning: recoveredFromStorageWarning
        )
    }

    private func reevaluateAfterCapacityRestored(
        pairs: Set<DomainAgentSessionLinkPairKey>,
        sessions: Set<UUID>
    ) {
        bridge?.handleTurnBudgetCapacityRestored(pairs: pairs, sessionIDs: sessions)
    }

    private func notifyPairHoldStateChanged(_ pair: DomainAgentSessionLinkPairKey) {
        bridge?.refreshTurnBudgetPresentation(forSessionIDs: [pair.lowID, pair.highID])
    }

    // MARK: - Cache & Warning Helpers

    private func mergeRecordsMonotonically(_ records: [OverseerTurnUsageRecord]) {
        for record in records {
            guard let pair = record.pair.domainPairKey else { continue }
            if let existing = usageByPair[pair], existing.revision > record.revision {
                continue
            }
            usageByPair[pair] = record
        }
    }

    private func recordStorageUnavailable(_ message: String) {
        storageUnavailableDiagnostic = message
        bridge?.reportPersistenceWarning(id: Self.warningID, message: message)
    }

    @discardableResult
    private func clearStorageWarning(reevaluateIfRecovered: Bool = false) -> Bool {
        guard storageUnavailableDiagnostic != nil else { return false }
        storageUnavailableDiagnostic = nil
        bridge?.dismissPersistenceWarnings(ids: [Self.warningID])
        if reevaluateIfRecovered, effectiveLimit() > 0 {
            bridge?.handleTurnBudgetStorageRecovered()
            #if DEBUG
                test_onStorageRecovered?()
            #endif
        }
        return true
    }

    // MARK: - Testing Seams

    #if DEBUG
        func test_installBacking(_ backing: any AgentSessionLinkTurnBudgetBacking, ensureIfEnabled: Bool = true) {
            writer.replaceBacking(backing)
            usageByPair.removeAll()
            loadedPairs.removeAll()
            consumedLocalResetTokens.removeAll()
            storageUnavailableDiagnostic = nil
            if ensureIfEnabled, effectiveLimit() > 0 {
                writer.submitEnsureTable()
            }
        }

        func test_drainWriter() async {
            await writer.drain()
        }

        func test_resetCachedState() {
            usageByPair.removeAll()
            loadedPairs.removeAll()
            consumedLocalResetTokens.removeAll()
            storageUnavailableDiagnostic = nil
            previousEffectiveLimit = currentAutomaticLinkTurnLimit()
        }

        func test_seedCachedUsage(_ record: OverseerTurnUsageRecord) {
            guard let pair = record.pair.domainPairKey else { return }
            loadedPairs.insert(pair)
            usageByPair[pair] = record
        }
    #endif
}
