import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptPersistence

// Durable oversight intents: directed relationships and, for derived exact-target links, the
// user-consent scope they depend on. This reference can restrict restoration, never invent authority.
//
// Owns the Codable document, the persistence mode, the runtime token that fences one load/mutate
// attempt, and the load/mutation contracts. `AgentSessionOversightLaunchCoordinator` replays these
// intents into live links once both endpoints are restoration-ready; `AgentSessionLinkRuntimeBridge`
// writes them on link creation and removal. Invariants: the durable payload carries no link IDs,
// generations, endpoint incarnations, or Auto-wake/snooze state — those are process-local and are
// re-derived on restore — and every mutation is token-fenced so a stale attempt cannot overwrite a
// newer document. Saved levels constrain restoration; no row by itself supplies live consent.

// MARK: - Durable model

/// One ordered direction or the distinct, canonical Messages slot. For Messages the two UUIDs
/// are low/high only: they never identify an observer or confer any observation rights.
/// Codable is exclusively the legacy document codec. SQLite dispatches separately by shape.
package struct AgentSessionOversightIntent: Codable, Hashable {
    package let observerSessionID: UUID
    package let targetSessionID: UUID
    package let sourceScopeID: UUID?

    package let level: DomainAgentSessionLinkLevel

    package init(
        observerSessionID: UUID,
        targetSessionID: UUID,
        sourceScopeID: UUID? = nil,
        level: DomainAgentSessionLinkLevel = .manage
    ) {
        let key = level == .messages ? DomainAgentSessionLinkPairKey(observerSessionID, targetSessionID) : nil
        self.observerSessionID = key?.lowID ?? observerSessionID
        self.targetSessionID = key?.highID ?? targetSessionID
        self.sourceScopeID = sourceScopeID
        self.level = level
    }

    package var isMessages: Bool {
        level == .messages
    }

    package var pairKey: DomainAgentSessionLinkPairKey? {
        DomainAgentSessionLinkPairKey(observerSessionID, targetSessionID)
    }

    package var messagesKey: Self {
        .init(observerSessionID: observerSessionID, targetSessionID: targetSessionID, level: .messages)
    }

    func matchesValue(_ other: Self) -> Bool {
        self == other && level == other.level && sourceScopeID == other.sourceScopeID
    }

    /// The relationship is the row key. Consent provenance is immutable payload, not another pair.
    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isMessages == rhs.isMessages && lhs.observerSessionID == rhs.observerSessionID && lhs.targetSessionID == rhs.targetSessionID
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(isMessages)
        hasher.combine(observerSessionID)
        hasher.combine(targetSessionID)
    }

    /// A session can never oversee itself, so such a row is invalid by construction rather than
    /// merely unsatisfiable. Filtered on load and refused on insert.
    package var isSelfPair: Bool {
        observerSessionID == targetSessionID
    }

    /// Canonical ordering for normalized writes: observer UUID, then target UUID.
    package static func canonicallyOrdered(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.observerSessionID != rhs.observerSessionID {
            return lhs.observerSessionID.uuidString < rhs.observerSessionID.uuidString
        }
        if lhs.targetSessionID != rhs.targetSessionID {
            return lhs.targetSessionID.uuidString < rhs.targetSessionID.uuidString
        }
        return !lhs.isMessages && rhs.isMessages
    }

    package func touches(sessionID: UUID) -> Bool {
        observerSessionID == sessionID || targetSessionID == sessionID
    }
}

/// Versioned on-disk envelope. Swift's synthesized decoder ignores the legacy `delegations`
/// key while retaining the directed `links`, and every subsequent write omits that key.
package struct AgentSessionOversightIntentDocument: Codable {
    package static let currentVersion = 1

    package let version: Int
    package let links: [AgentSessionOversightIntent]

    package init(version: Int = AgentSessionOversightIntentDocument.currentVersion, links: [AgentSessionOversightIntent]) {
        self.version = version
        self.links = links
    }
}

// MARK: - Launch policy

/// How this launch is allowed to interact with the durable oversight file.
///
/// Derived once in `AppLaunchConfiguration` so no call site infers it independently from a mix of
/// suppression flags and the auto-restore preference.
package enum AgentSessionOversightPersistenceMode: Equatable {
    /// Read/write the production file and run a bounded automatic launch restore epoch.
    case enabled
    /// Read/write the production file, but start no automatic restore epoch. Saved intents stay
    /// dormant; explicit Add/Stop still work and still persist.
    case dormant
    /// Perform **no** production file I/O at all: no read, existence check, write, move, or
    /// quarantine. Deterministic UI-test and persistence-suppressed launches.
    case suppressed

    package var performsProductionFileIO: Bool {
        self != .suppressed
    }

    package var allowsAutomaticRestore: Bool {
        self == .enabled
    }
}

// MARK: - Runtime token

/// Process-local identity of one durable pair's current membership.
///
/// Never encoded. Loaded rows receive fresh tokens, and a remove/re-add cycle allocates a new one.
/// An idempotent re-add of an existing row deliberately reuses its token and advances the separate
/// assertion generation, so both stale-token and stale-same-token cleanup compare out safely.
package struct AgentSessionOversightIntentToken: Hashable {
    /// Identifies the store instance that minted this token. A token from a previous store (or from
    /// a test's temporary store) can never match a current one.
    package let storeProcessGeneration: UUID
    package let pair: AgentSessionOversightIntent
    /// Monotonic per-store revision at mint time. Distinguishes token A from token B for the same
    /// pair after a remove/re-add cycle.
    package let pairRevision: UInt64

    package init(
        storeProcessGeneration: UUID,
        pair: AgentSessionOversightIntent,
        pairRevision: UInt64
    ) {
        self.storeProcessGeneration = storeProcessGeneration
        self.pair = pair
        self.pairRevision = pairRevision
    }
}

// MARK: - Load contract

/// Why durable oversight state cannot currently be read or mutated.
///
/// Every case preserves the file on disk untouched. RepoPrompt never salvages part of a document,
/// truncates it, or evicts rows to fit a limit.
package enum AgentSessionOversightPersistenceBlockReason: Equatable {
    /// The file was written by a newer RepoPrompt version.
    case unsupportedFutureSchema(onDiskVersion: Int, supportedVersion: Int)
    /// The file could not be read, or could not be backed up after failing to decode.
    case unreadable
    /// The file exceeds the defensive byte cap.
    case fileTooLarge(byteCount: Int)
    /// The document decoded but declares more rows than the defensive row cap.
    case tooManyRows(rowCount: Int)

    /// Enum-like label for diagnostics. Deliberately carries no byte counts, paths, or row contents.
    package var diagnosticLabel: String {
        switch self {
        case .unsupportedFutureSchema: "future_schema"
        case .unreadable: "unreadable"
        case .fileTooLarge: "file_too_large"
        case .tooManyRows: "too_many_rows"
        }
    }
}

package struct AgentSessionOversightIntentReadyLoad: Equatable {
    package enum Source: String, Equatable {
        /// No file existed. The store starts empty and writable.
        case missing
        /// A supported document was read.
        case loaded
        /// A malformed supported-schema document was moved to `Backups/` intact; the store starts
        /// empty and writable.
        case quarantined
    }

    package var repositoryRowCount: Int = 0
    package var invalidRowCount: Int = 0
    package let source: Source
    package let storeRevision: UInt64
    /// Legacy launch worklists restore Manage by default. Only level-aware consumers may use allLinkTokens.
    package let tokenByPair: [AgentSessionOversightIntent: AgentSessionOversightIntentToken]
    package let allLinkTokens: [AgentSessionOversightIntent: AgentSessionOversightIntentToken]

    package var pairs: Set<AgentSessionOversightIntent> {
        Set(allLinkTokens.keys)
    }

    package init(
        repositoryRowCount: Int = 0,
        invalidRowCount: Int = 0,
        source: Source,
        storeRevision: UInt64,
        tokenByPair: [AgentSessionOversightIntent: AgentSessionOversightIntentToken]
    ) {
        self.repositoryRowCount = repositoryRowCount
        self.invalidRowCount = invalidRowCount
        self.source = source
        self.storeRevision = storeRevision
        allLinkTokens = tokenByPair
        self.tokenByPair = tokenByPair.filter { $0.value.pair.level == .manage }
    }
}

package enum AgentSessionOversightIntentLoadResult: Equatable {
    case ready(AgentSessionOversightIntentReadyLoad)
    case blocked(AgentSessionOversightPersistenceBlockReason)
    case suppressed
}

// MARK: - Mutation contract

package struct AgentSessionOversightIntentTokenTransition: Equatable {
    package let pair: AgentSessionOversightIntent
    package let before: AgentSessionOversightIntentToken?
    package let after: AgentSessionOversightIntentToken?

    package init(
        pair: AgentSessionOversightIntent,
        before: AgentSessionOversightIntentToken?,
        after: AgentSessionOversightIntentToken?
    ) {
        self.pair = pair
        self.before = before
        self.after = after
    }
}

/// One current row included in an atomic bulk-removal attempt.
///
/// Failed committed-deletion cleanup needs both values: the token qualifies the retry, while the
/// assertion generation prevents an older same-token owner from deleting a later explicit reassertion.
package struct AgentSessionOversightIntentCurrentAttempt: Equatable {
    package let token: AgentSessionOversightIntentToken
    package let assertionGeneration: UInt64

    package init(
        token: AgentSessionOversightIntentToken,
        assertionGeneration: UInt64
    ) {
        self.token = token
        self.assertionGeneration = assertionGeneration
    }
}

/// Exact before/after report for one attempted mutation.
///
/// `outcome` describes the live intent decision; `saveState` describes continuity separately.
/// Only an acknowledged SQLite commit is durable, never the mere existence of a live token.
package struct AgentSessionOversightIntentMutationReceipt: Equatable {
    package enum Outcome: String, Equatable {
        /// The live intent changed; inspect saveState for its separate continuity result.
        case applied
        /// The requested state was already true. No write, no revision change, token preserved.
        case unchanged
        /// The pair is not present, so there was nothing to remove.
        case absent
        /// The pair is present under a **different** token. Nothing was removed.
        case tokenMismatch
        /// Persistence is unavailable in this launch, or the file is preserved/blocked.
        case blocked
        /// Encoding or atomic replacement failed. Old disk and memory state survive.
        case writeFailed
    }

    package let outcome: Outcome
    package let storeRevisionBefore: UInt64
    package let storeRevisionAfter: UInt64
    package let transitions: [AgentSessionOversightIntentTokenTransition]
    package let wroteFile: Bool
    /// The pair's assertion generation after this mutation, for the single-pair operations that have
    /// one. Callers capture it and hand it back to `remove(_:ifCurrent:assertedAt:)`.
    package var assertionGeneration: UInt64?
    /// Atomic snapshot of every current row a bulk removal attempted.
    ///
    /// Populated only when the bulk write is blocked or fails; `transitions` remains reserved for
    /// committed before/after changes.
    package var attemptedCurrentByPair: [AgentSessionOversightIntent: AgentSessionOversightIntentCurrentAttempt] = [:]

    package var operationID: UUID?
    package var saveState: String = "saved"
    package var saveError: String?

    package var isDurable: Bool {
        (outcome == .applied || outcome == .unchanged) && saveState == "saved"
    }

    /// The token this pair holds after the mutation, when the mutation left one.
    package func token(for pair: AgentSessionOversightIntent) -> AgentSessionOversightIntentToken? {
        transitions.first { $0.pair == pair }?.after
    }

    package init(
        outcome: Outcome,
        storeRevisionBefore: UInt64,
        storeRevisionAfter: UInt64,
        transitions: [AgentSessionOversightIntentTokenTransition],
        wroteFile: Bool,
        assertionGeneration: UInt64? = nil,
        attemptedCurrentByPair: [AgentSessionOversightIntent: AgentSessionOversightIntentCurrentAttempt] = [:],
        operationID: UUID? = nil,
        saveError: String? = nil
    ) {
        self.outcome = outcome
        self.storeRevisionBefore = storeRevisionBefore
        self.storeRevisionAfter = storeRevisionAfter
        self.transitions = transitions
        self.wroteFile = wroteFile
        self.assertionGeneration = assertionGeneration
        self.attemptedCurrentByPair = attemptedCurrentByPair
        self.operationID = operationID
        self.saveError = saveError
    }
}

/// Captured before presenting confirmation. Revalidate against all three slots after suspension,
/// including an absent slot's assertion fence (a local add/remove ABA) and terminal row revision.
package struct AgentSessionLinkPairReview: Equatable {
    package struct Slot: Equatable {
        package let key: AgentSessionOversightIntent
        package let token: AgentSessionOversightIntentToken?
        package let assertion: UInt64
        package let revision: Int64?
    }

    fileprivate let store: UUID
    package let forward: Slot
    package let reverse: Slot
    package let messages: Slot

    fileprivate var expectation: OverseerLinkPairExpectation {
        .init(
            lowID: messages.key.observerSessionID,
            highID: messages.key.targetSessionID,
            forward: forward.revision,
            reverse: reverse.revision,
            messages: messages.revision
        )
    }
}

// MARK: - Store

/// Process-local intent tokens and an asynchronous transactional continuity outbox.
/// Live user changes install before saving. A pending/failed save never masquerades as a durable
/// receipt; exact tokens and assertion generations still fence stale cleanup and reassertion.
package actor AgentSessionOversightIntentStore {
    package static let filename = "agentSessionOversightLinks.json"
    package static let backupsDirectoryName = "Backups"
    package static let maxFileByteCount = 16 * 1024 * 1024
    package static let maxDecodedRowCount = 65536
    private let mode: AgentSessionOversightPersistenceMode
    private let repository: OverseerContinuityRepository
    private let beforeCommit: @Sendable () throws -> Void
    private let processGeneration: UUID
    private var tokenByPair: [AgentSessionOversightIntent: AgentSessionOversightIntentToken] = [:]
    /// Counts live intent slots, not counterparts or saved rows. A waiting Messages slot
    /// counts separately from either direction; terminal downgrade guards have no token.
    private var relationshipCountBySession: [UUID: Int] = [:]
    private var assertions: [AgentSessionOversightIntent: UInt64] = [:]
    /// Only the initial validated load and this outbox's own acknowledgments advance the base.
    private var savedRows: [String: OverseerContinuityRow] = [:]
    private var protectedIDs: Set<String> = []
    private var conflictedPairs: Set<DomainAgentSessionLinkPairKey> = []
    private var storeRevision: UInt64 = 0
    private var didLoad = false
    private var lastFailure: String?
    private var recoveryWarning: String?
    private var rejectedOperations: [UUID: String] = [:]
    private struct Pending {
        let id: UUID
        let transitions: [AgentSessionOversightIntentTokenTransition]
        /// Canonical Messages key for a pair CAS, nil for an independent withdrawal.
        var pair: AgentSessionOversightIntent?
        var guards: [AgentSessionOversightIntent] = []
        var mutations: [OverseerContinuityMutation]?
        var expectation: OverseerLinkPairExpectation?
    }

    private var pending: [Pending] = []
    private var saving: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryDelay: UInt64 = 1

    package init(
        fileURL: URL,
        backupsDirectoryURL _: URL,
        mode: AgentSessionOversightPersistenceMode,
        fileManager _: FileManager = .default,
        beforeCommit: @escaping @Sendable () throws -> Void = {},
        now _: @escaping @Sendable () -> Date = { Date() },
        makeUUID _: @escaping @Sendable () -> UUID = { UUID() },
        storeProcessGeneration: UUID = UUID(),
        maxFileByteCount _: Int = maxFileByteCount,
        maxDecodedRowCount _: Int = maxDecodedRowCount,
        restorePerfRecorder _: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
        databaseURL: URL? = nil,
        profile: String = "temporary-overseer",
        legacyPolicy: OverseerLegacyPolicy = .sameProfile
    ) {
        self.mode = mode
        self.beforeCommit = beforeCommit
        processGeneration = storeProcessGeneration
        repository = OverseerContinuityRepository(databaseURL: databaseURL ?? fileURL.deletingLastPathComponent().appendingPathComponent("Overseer/continuity.sqlite"), profile: profile, legacyURL: fileURL, kind: .link, mode: mode, legacyPolicy: legacyPolicy)
    }

    package static func production(
        mode: AgentSessionOversightPersistenceMode,
        fileManager: FileManager = .default,
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder()
    ) -> AgentSessionOversightIntentStore {
        let locations = OverseerContinuityRepository.production(fileManager: fileManager)
        return .init(
            fileURL: locations.legacyDirectory.appendingPathComponent(filename),
            backupsDirectoryURL: locations.legacyDirectory,
            mode: mode,
            restorePerfRecorder: restorePerfRecorder,
            databaseURL: locations.databaseURL,
            profile: locations.profile,
            legacyPolicy: locations.legacyFactsPolicy
        )
    }

    package var persistenceMode: AgentSessionOversightPersistenceMode {
        mode
    }

    package var diagnostic: String? {
        lastFailure ?? rejectedOperations.values.sorted().first ?? recoveryWarning ?? repository.diagnostic
    }

    package var saveState: String {
        guard mode.performsProductionFileIO else { return "not_persisted" }
        return lastFailure != nil || !rejectedOperations.isEmpty ? "failed" : !pending.isEmpty ? "pending" : "saved"
    }

    private var repositoryRowCount = 0
    private var invalidRowCount = 0

    package func loadForLaunch() async -> AgentSessionOversightIntentLoadResult {
        guard mode.performsProductionFileIO else { return .suppressed }
        if !didLoad {
            do {
                let repository = repository
                let rows = try await Task.detached { try repository.load() }.value
                // Concurrent initial callers can return in either order. Never reinstall a baseline.
                if let readyLaunchLoad { return .ready(readyLaunchLoad) }
                var invalidIDs: [String] = []
                let validated = rows.compactMap { row -> (OverseerContinuityRow, AgentSessionOversightIntent)? in
                    do {
                        return try (row, AgentSessionOversightIntent.decodeLink(row))
                    } catch {
                        invalidIDs.append(row.id)
                        protectedIDs.insert(row.id)
                        if let owner = row.ownerID.flatMap(UUID.init(uuidString:)),
                           let anchor = row.anchorID.flatMap(UUID.init(uuidString:))
                        {
                            protectedIDs.insert(AgentSessionOversightIntent(observerSessionID: owner, targetSessionID: anchor, level: .messages).continuityID)
                        }
                        return nil
                    }
                }
                repositoryRowCount = rows.count
                invalidRowCount = invalidIDs.count
                recoveryWarning = invalidIDs.isEmpty ? nil : "Invalid link entries remain preserved and inactive for recovery: \(invalidIDs.joined(separator: ", ")). Other valid rows restore normally."
                for (row, pair) in validated {
                    savedRows[row.id] = row
                    if !row.terminal { installToken(mint(pair)) }
                }
                didLoad = true
                lastFailure = nil
                // A recovered read may have no pending writes to publish its ready transition.
                postContinuityChange()
            } catch {
                if let readyLaunchLoad { return .ready(readyLaunchLoad) }
                lastFailure = "\(AgentSessionOversightPersistenceCopy.unreadable) Loading will retry automatically (\(error))."
                scheduleRetry()
                return .blocked(.unreadable)
            }
        }
        return .ready(.init(repositoryRowCount: repositoryRowCount, invalidRowCount: invalidRowCount, source: tokenByPair.isEmpty ? .missing : .loaded, storeRevision: storeRevision, tokenByPair: tokenByPair))
    }

    /// Observes readiness without starting another read or retry from a notification consumer.
    package var readyLaunchLoad: AgentSessionOversightIntentReadyLoad? {
        guard didLoad else { return nil }
        return .init(repositoryRowCount: repositoryRowCount, invalidRowCount: invalidRowCount, source: tokenByPair.isEmpty ? .missing : .loaded, storeRevision: storeRevision, tokenByPair: tokenByPair)
    }

    private typealias Intent = AgentSessionOversightIntent
    private typealias Transition = AgentSessionOversightIntentTokenTransition

    private func installToken(_ token: AgentSessionOversightIntentToken) {
        let pair = token.pair
        guard tokenByPair.updateValue(token, forKey: pair) == nil else { return }
        relationshipCountBySession[pair.observerSessionID, default: 0] += 1
        relationshipCountBySession[pair.targetSessionID, default: 0] += 1
    }

    private func removeToken(for pair: Intent) {
        guard tokenByPair.removeValue(forKey: pair) != nil else { return }
        for id in [pair.observerSessionID, pair.targetSessionID] {
            relationshipCountBySession[id, default: 0] -= 1
            if relationshipCountBySession[id] == 0 { relationshipCountBySession[id] = nil }
        }
    }

    /// Retirement must not interpret a missing launch baseline as an empty inventory.
    package func hasOtherRelationship(forSessionID id: UUID, excluding direction: AgentSessionOversightIntent? = nil) -> Bool {
        guard didLoad || !mode.performsProductionFileIO else { return true }
        let count = relationshipCountBySession[id, default: 0]
        guard let direction, !direction.isMessages, direction.touches(sessionID: id), tokenByPair[direction] != nil else {
            return count > 0
        }
        return count > 1
    }

    private func review(_ intent: Intent) -> AgentSessionLinkPairReview? {
        guard let key = intent.pairKey, didLoad || !mode.performsProductionFileIO else { return nil }
        let messages = intent.messagesKey
        let low = key.lowID, high = key.highID
        let forward = Intent(observerSessionID: low, targetSessionID: high)
        let reverse = Intent(observerSessionID: high, targetSessionID: low)
        guard !conflictedPairs.contains(key),
              ![forward, reverse, messages].contains(where: { protectedIDs.contains($0.continuityID) }) else { return nil }
        func slot(_ key: Intent) -> AgentSessionLinkPairReview.Slot {
            .init(key: key, token: tokenByPair[key], assertion: assertions[key, default: 0], revision: savedRows[key.continuityID]?.revision)
        }
        return .init(store: processGeneration, forward: slot(forward), reverse: slot(reverse), messages: slot(messages))
    }

    /// No implicit I/O or waiting on another edit. Ask again after initial load / save settlement.
    package func pairReview(for intent: AgentSessionOversightIntent) -> AgentSessionLinkPairReview? {
        guard let current = review(intent), !pending.contains(where: { operation in
            operation.pair == current.messages.key || operation.transitions.contains { $0.pair.messagesKey == current.messages.key }
        }) else { return nil }
        return current
    }

    /// Legacy Oversee and scoped Add never infer a level change or a change of consent source.
    /// An explicit editor confirmation is required to consume independent user Messages evidence.
    package func insert(
        _ pair: AgentSessionOversightIntent,
        confirmed: AgentSessionLinkPairReview? = nil
    ) async -> AgentSessionOversightIntentMutationReceipt {
        guard !pair.isSelfPair, pair.level == .manage else { return receipt(.blocked, before: storeRevision, transitions: []) }
        if !didLoad, mode.performsProductionFileIO { _ = await loadForLaunch() }
        guard let current = review(pair) else { return receipt(.blocked, before: storeRevision, transitions: []) }
        if let confirmed, confirmed != pairReview(for: pair) { return receipt(.tokenMismatch, before: storeRevision, transitions: []) }
        let old = tokenByPair[pair]
        if let old {
            guard old.pair.matchesValue(pair) || (pair.sourceScopeID != nil && old.pair.sourceScopeID == nil && old.pair.level == .manage)
            else { return receipt(.blocked, before: storeRevision, transitions: []) }
        }
        let messages = current.messages
        let consumesMessages = pair.sourceScopeID == nil && messages.token != nil && confirmed != nil
        if old == nil, pair.sourceScopeID == nil, messages.token != nil, !consumesMessages {
            return receipt(.blocked, before: storeRevision, transitions: [])
        }
        let before = storeRevision
        storeRevision &+= 1
        let token = old ?? mint(pair)
        installToken(token)
        assertions[token.pair, default: 0] &+= 1
        var transitions = [Transition(pair: token.pair, before: old, after: token)]
        if consumesMessages {
            removeToken(for: messages.key)
            transitions.append(.init(pair: messages.key, before: messages.token, after: nil))
        }
        var result = enqueuePair(current, before: before, transitions: transitions, chainedAdd: confirmed == nil)
        result.assertionGeneration = assertions[token.pair]
        return result
    }

    /// Confirmed whole-pair decision submitted from the Link & Edit UI or Unlink sessions flow.
    package enum PairDecision {
        case link(forward: DomainAgentSessionLinkLevel, reverse: DomainAgentSessionLinkLevel)
        case unlink
    }

    package func confirmPair(_ reviewed: AgentSessionLinkPairReview, decision: PairDecision) -> AgentSessionOversightIntentMutationReceipt {
        guard reviewed == pairReview(for: reviewed.messages.key) else { return receipt(.tokenMismatch, before: storeRevision, transitions: []) }
        var desired: [Intent: Intent] = [:]
        if case let .link(forward, reverse) = decision {
            for (slot, level) in [(reviewed.forward, forward), (reviewed.reverse, reverse)] {
                if let scoped = slot.token?.pair, scoped.sourceScopeID != nil {
                    guard scoped.level == level else { return receipt(.blocked, before: storeRevision, transitions: []) }
                    desired[slot.key] = scoped
                } else if level != .messages {
                    desired[slot.key] = Intent(observerSessionID: slot.key.observerSessionID, targetSessionID: slot.key.targetSessionID, level: level)
                }
            }
            if !desired.values.contains(where: { $0.sourceScopeID == nil }) {
                desired[reviewed.messages.key] = reviewed.messages.key
            }
        }
        let before = storeRevision
        var transitions: [Transition] = []
        var guards: [Intent] = []
        for slot in [reviewed.forward, reviewed.reverse, reviewed.messages] {
            if let value = desired[slot.key] {
                if slot.token?.pair.matchesValue(value) == true { continue }
                storeRevision &+= 1
                let token = mint(value)
                removeToken(for: slot.key)
                installToken(token)
                assertions[value, default: 0] &+= 1
                transitions.append(.init(pair: value, before: slot.token, after: token))
            } else if let old = slot.token {
                storeRevision &+= 1
                removeToken(for: slot.key)
                transitions.append(.init(pair: old.pair, before: old, after: nil))
            } else if mode.performsProductionFileIO, slot.revision == nil, !slot.key.isMessages {
                guards.append(slot.key)
            }
        }
        return enqueuePair(reviewed, before: before, transitions: transitions, guards: guards)
    }

    /// Unlinks every slot of a pair in one FIFO operation. When `reviewed` is provided, requires
    /// an exact clean three-slot fence; when `reviewed` is `nil` (a prior save for this pair is
    /// pending retry), queues the withdrawal behind the pending outbox entry so tombstones are
    /// never skipped and a queued grant cannot resurrect on relaunch.
    package func unlinkPair(
        _ intent: AgentSessionOversightIntent,
        reviewed: AgentSessionLinkPairReview? = nil
    ) -> AgentSessionOversightIntentMutationReceipt {
        if let reviewed {
            return confirmPair(reviewed, decision: .unlink)
        }
        guard let current = review(intent) else {
            return receipt(.blocked, before: storeRevision, transitions: [])
        }
        let before = storeRevision
        var transitions: [Transition] = []
        var guards: [Intent] = []
        for slot in [current.forward, current.reverse, current.messages] {
            if let old = slot.token {
                storeRevision &+= 1
                removeToken(for: slot.key)
                transitions.append(.init(pair: old.pair, before: old, after: nil))
            } else if mode.performsProductionFileIO, slot.revision == nil, !slot.key.isMessages {
                guards.append(slot.key)
            }
        }
        guard !transitions.isEmpty else {
            return receipt(.unchanged, before: before, transitions: [])
        }
        return enqueuePair(current, before: before, transitions: transitions, guards: guards, chainedAdd: true)
    }

    /// Compensates a post-store-commit failure (such as a mid-save window close or deletion) in ONE
    /// FIFO three-slot operation fenced on the exact minted tokens from the preceding commit.
    /// Restores `targetSlots` (for ordinary captured closes preserving prior intent) or clears all
    /// slots (when `targetSlots` is empty for non-parked closes, deletions, or empty starts).
    package func compensatePairCommit(
        canonical: AgentSessionOversightIntent,
        expectedTokens: [AgentSessionOversightIntent: AgentSessionOversightIntentToken?],
        targetSlots: [AgentSessionOversightIntent: AgentSessionOversightIntent]
    ) -> AgentSessionOversightIntentMutationReceipt {
        let before = storeRevision
        guard let current = review(canonical) else {
            return receipt(.blocked, before: before, transitions: [])
        }
        for slot in [current.forward, current.reverse, current.messages] {
            let expected = expectedTokens[slot.key] ?? nil
            guard slot.token == expected else {
                return receipt(.tokenMismatch, before: before, transitions: [])
            }
        }
        var transitions: [Transition] = []
        var guards: [Intent] = []
        for slot in [current.forward, current.reverse, current.messages] {
            if let desired = targetSlots[slot.key] {
                if slot.token?.pair.matchesValue(desired) == true { continue }
                storeRevision &+= 1
                let token = mint(desired)
                removeToken(for: slot.key)
                installToken(token)
                assertions[desired, default: 0] &+= 1
                transitions.append(.init(pair: desired, before: slot.token, after: token))
            } else if let old = slot.token {
                storeRevision &+= 1
                removeToken(for: slot.key)
                transitions.append(.init(pair: old.pair, before: old, after: nil))
            } else if mode.performsProductionFileIO, slot.revision == nil, !slot.key.isMessages {
                guards.append(slot.key)
            }
        }
        guard !transitions.isEmpty else {
            return receipt(.unchanged, before: before, transitions: [])
        }
        return enqueuePair(current, before: before, transitions: transitions, guards: guards, chainedAdd: true)
    }

    private func enqueuePair(
        _ reviewed: AgentSessionLinkPairReview,
        before: UInt64,
        transitions: [Transition],
        guards: [Intent] = [],
        chainedAdd: Bool = false
    ) -> AgentSessionOversightIntentMutationReceipt {
        let writes = transitions.filter { $0.before != $0.after }
        let changed = !writes.isEmpty || !guards.isEmpty
        let operation = changed && mode.performsProductionFileIO ? UUID() : nil
        if let operation {
            pending.append(.init(
                id: operation,
                transitions: writes,
                pair: reviewed.messages.key,
                guards: guards,
                expectation: chainedAdd ? nil : reviewed.expectation
            ))
            startSaving()
        }
        var result = receipt(changed ? .applied : .unchanged, before: before, transitions: transitions)
        result.operationID = operation
        return result
    }

    package func remove(
        _ pair: AgentSessionOversightIntent,
        ifCurrent token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64? = nil,
        retirementAuthorization: DomainAgentSessionLinkCommitAuthorization? = nil
    ) async -> AgentSessionOversightIntentMutationReceipt {
        let before = storeRevision
        if let retirementAuthorization {
            let lease = retirementAuthorization.lease
            guard lease.capability == .manage, !pair.isMessages,
                  lease.observer.sessionID == pair.observerSessionID, lease.target.sessionID == pair.targetSessionID,
                  tokenByPair[pair] == token, !hasOtherRelationship(forSessionID: pair.targetSessionID, excluding: pair)
            else { return receipt(.blocked, before: before, transitions: []) }
        }
        guard let current = tokenByPair[pair] else { return receipt(.absent, before: before, transitions: []) }
        guard current == token, generation.map({ $0 == assertions[pair, default: 0] }) ?? true else {
            return receipt(.tokenMismatch, before: before, transitions: [.init(pair: pair, before: current, after: current)])
        }
        if let retirementAuthorization {
            // Linearize withdrawal against the local mutation, never against disk I/O.
            do {
                try retirementAuthorization.withAuthorization { removeToken(for: pair) }
            } catch {
                return receipt(.blocked, before: before, transitions: [])
            }
        } else {
            removeToken(for: pair)
        }
        storeRevision &+= 1
        let transitions = [AgentSessionOversightIntentTokenTransition(pair: current.pair, before: current, after: nil)]
        let operation = mode.performsProductionFileIO ? UUID() : nil
        if let operation {
            pending.append(.init(id: operation, transitions: transitions))
            startSaving()
        }
        var value = receipt(.applied, before: before, transitions: transitions)
        value.operationID = operation
        return value
    }

    package func removeAll(containing sessionID: UUID) async -> AgentSessionOversightIntentMutationReceipt {
        let before = storeRevision
        let transitions = tokenByPair.filter { $0.key.touches(sessionID: sessionID) }.map { AgentSessionOversightIntentTokenTransition(pair: $0.key, before: $0.value, after: nil) }
        guard !transitions.isEmpty else { return receipt(.unchanged, before: before, transitions: []) }
        for transition in transitions {
            removeToken(for: transition.pair)
        }
        storeRevision &+= 1
        let operation = mode.performsProductionFileIO ? UUID() : nil
        if let operation {
            pending.append(.init(id: operation, transitions: transitions))
            startSaving()
        }
        var value = receipt(.applied, before: before, transitions: transitions)
        value.operationID = operation
        return value
    }

    private func receipt(
        _ outcome: AgentSessionOversightIntentMutationReceipt.Outcome,
        before: UInt64,
        transitions: [AgentSessionOversightIntentTokenTransition]
    ) -> AgentSessionOversightIntentMutationReceipt {
        var receipt = AgentSessionOversightIntentMutationReceipt(
            outcome: outcome,
            storeRevisionBefore: before,
            storeRevisionAfter: storeRevision,
            transitions: transitions,
            wroteFile: false
        )
        receipt.saveState = saveState
        receipt.saveError = diagnostic
        return receipt
    }

    private func startSaving() {
        guard mode.performsProductionFileIO, saving == nil, !pending.isEmpty else { return }
        postContinuityChange()
        saving = Task { [weak self] in
            guard let self else { return }
            await drain()
        }
    }

    private func flushAttempt() async {
        startSaving()
        await saving?.value
    }

    package static let continuityDidChangeNotificationName = Notification.Name("RepoPrompt.agentOverseerContinuityDidChange")

    private func postContinuityChange() {
        Task { @MainActor in NotificationCenter.default.post(name: Self.continuityDidChangeNotificationName, object: nil) }
    }

    /// Only earlier FIFO operations on this owner can advance a captured slot. Never refresh
    /// revisions from a competing writer or rebuild a request after an uncertain acknowledgment.
    private func prepare(_ operation: Pending) throws -> Pending {
        var prepared = operation
        if let key = operation.pair {
            guard let current = review(key), operation.expectation == nil || operation.expectation == current.expectation else {
                throw OverseerContinuityError.revisionConflict
            }
            prepared.expectation = current.expectation
        }
        var mutations = try operation.transitions.map { transition -> OverseerContinuityMutation in
            let pair = transition.pair
            let previous = savedRows[pair.continuityID]
            if transition.after != nil {
                return try .put(pair.linkRow(replacing: previous), expectedRevision: previous?.revision)
            }
            if let previous { return .remove(kind: .link, id: previous.id, expectedRevision: previous.revision) }
            return try .put(pair.linkRow(terminal: true), expectedRevision: nil)
        }
        for key in operation.guards {
            if let existing = savedRows[key.continuityID] {
                guard existing.terminal else { throw OverseerContinuityError.revisionConflict }
                continue
            }
            try mutations.append(.put(key.linkRow(terminal: true), expectedRevision: nil))
        }
        prepared.mutations = mutations
        return prepared
    }

    private func acknowledge(_ mutations: [OverseerContinuityMutation], receipt: OverseerContinuityReceipt) {
        let revision = receipt.revision
        let changed = Set(receipt.affectedIDs)
        for mutation in mutations {
            switch mutation {
            case var .put(row, _):
                row.revision = revision
                savedRows[row.id] = row
            case let .remove(_, id, _):
                guard changed.contains(id) else { continue }
                savedRows[id]?.terminal = true
                savedRows[id]?.revision = revision
            default: preconditionFailure("Non-link mutation in link outbox")
            }
        }
    }

    private func drain() async {
        defer { saving = nil
            postContinuityChange()
        }
        while !pending.isEmpty {
            do {
                if pending[0].mutations == nil { pending[0] = try prepare(pending[0]) }
                guard let mutations = pending[0].mutations else { throw OverseerContinuityError.invalidTransition }
                let expectation = pending[0].expectation
                let operation = pending[0].id, repository = repository, hook = beforeCommit
                let committed = try await Task.detached {
                    try hook()
                    return try repository.commit(operationID: operation, mutations: mutations, origin: "live-link-owner", linkPair: expectation)
                }.value
                acknowledge(mutations, receipt: committed)
                pending.removeFirst()
                lastFailure = nil
                retryDelay = 1
            } catch {
                if let transition = error as? OverseerContinuityError, transition.isPermanentTransitionFailure {
                    let failed = pending.removeFirst()
                    if let key = failed.pair?.pairKey { conflictedPairs.insert(key) }
                    for change in failed.transitions {
                        if let key = change.pair.pairKey { conflictedPairs.insert(key) }
                    }
                    rejectedOperations[failed.id] = "Link continuity operation \(failed.id) was rejected (\(transition)); it was not saved and will not be retried automatically. Inspect the conflicting/deleted saved identity before making a fresh link decision. Other saves continue."
                    lastFailure = nil
                    continue
                }
                lastFailure = "Link continuity save failed (\(error)). The live link decision still applies; it is not durably saved or shared. Saving will retry."
                scheduleRetry()
                break
            }
        }
    }

    private func scheduleRetry() {
        guard retry == nil, mode.performsProductionFileIO else { return }
        let delay = retryDelay
        retryDelay = min(30, delay * 2)
        retry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
            await self?.retrySaving()
        }
    }

    package func retrySaving() async {
        retry = nil
        if !didLoad { _ = await loadForLaunch() }
        await flushAttempt()
    }

    private func mint(_ pair: AgentSessionOversightIntent) -> AgentSessionOversightIntentToken {
        .init(storeProcessGeneration: processGeneration, pair: pair, pairRevision: storeRevision)
    }

    package func assertionGeneration(for pair: AgentSessionOversightIntent) -> UInt64 {
        assertions[pair, default: 0]
    }

    package func allIntents() -> [AgentSessionOversightIntent] {
        tokenByPair.keys.filter { !$0.isMessages }.sorted(by: AgentSessionOversightIntent.canonicallyOrdered)
    }

    package func allLinkIntents() -> [AgentSessionOversightIntent] {
        tokenByPair.keys.sorted(by: AgentSessionOversightIntent.canonicallyOrdered)
    }

    package func isCurrent(_ token: AgentSessionOversightIntentToken) -> Bool {
        tokenByPair[token.pair] == token
    }

    package func token(for pair: AgentSessionOversightIntent) -> AgentSessionOversightIntentToken? {
        tokenByPair[pair]
    }

    package var currentRevision: UInt64 {
        storeRevision
    }

    package func serializationBarrier() async {
        await saving?.value
    }

    /// Waits for the save in progress, then answers whether every one of these links is linked
    /// again or no longer saved. Starts no save, so a removal waiting for its retry answers `false`.
    package func removalIsSaved(of pairs: [AgentSessionOversightIntent]) async -> Bool {
        await saving?.value
        return pairs.allSatisfy { pair in
            if tokenByPair[pair] != nil { return true }
            if pending.contains(where: { $0.transitions.contains { $0.pair == pair } }) { return false }
            // A rejected removal leaves its pair conflicted. An accepted one may keep a live cached
            // row, when a session deletion had already ended the saved link.
            return savedRows[pair.continuityID]?.terminal == true
                || pair.pairKey.map { !conflictedPairs.contains($0) } ?? true
        }
    }

    /// Links of this session that have ended although their removal is not saved, whether it still
    /// waits for a retry or was rejected.
    package func unsavedRemovals(touching sessionID: UUID) async -> [AgentSessionOversightIntent] {
        await saving?.value
        var ended = Set(pending.flatMap(\.transitions).filter { $0.after == nil }.map(\.pair))
        for key in conflictedPairs {
            ended.insert(.init(observerSessionID: key.lowID, targetSessionID: key.highID))
            ended.insert(.init(observerSessionID: key.highID, targetSessionID: key.lowID))
        }
        var unsaved: [AgentSessionOversightIntent] = []
        for pair in ended where !pair.isMessages && pair.touches(sessionID: sessionID) {
            if await !removalIsSaved(of: [pair]) { unsaved.append(pair) }
        }
        return unsaved
    }

    #if DEBUG
        /// Read-only test observation seam: the store's own task currently responsible for queued
        /// operations — the in-flight drain, or, while operations remain queued after a retryable
        /// failure, the scheduled retry. `nil` when nothing is queued or no attempt is scheduled.
        /// Starts, retries, and mutates nothing; `serializationBarrier` semantics are unchanged.
        package var test_outboxProgressTask: Task<Void, Never>? {
            saving ?? (pending.isEmpty ? nil : retry)
        }
    #endif
}
