import Foundation
import RepoPromptDomainRuntime
import RepoPromptPersistence

/// Canonical read-only saved-edge contract for external readers (such as Agents Map)
/// inspecting committed `Overseer/continuity.sqlite` `.link` rows.
///
/// Saved `.link` rows are durable continuity facts only — never live liveness, effective rights,
/// or runtime authorization. Only a validated live projection from RepoPrompt can claim liveness
/// or effective rights; `link-activity.sqlite` provides timestamps only.
public struct AgentsMapSavedEdge: Codable, Equatable, Hashable, Sendable {
    /// Canonical sorted session UUID pair (`lowSessionID.uuidString < highSessionID.uuidString`).
    public let lowSessionID: UUID
    public let highSessionID: UUID
    /// Saved directional level held by `lowSessionID` over `highSessionID`.
    public let lowToHighLevel: DomainAgentSessionLinkLevel
    /// Saved directional level held by `highSessionID` over `lowSessionID`.
    public let highToLowLevel: DomainAgentSessionLinkLevel
    /// Saved scope provenance for `lowSessionID -> highSessionID`, if scope-owned.
    /// Preserved for display/diagnostics only; never proves live scope consent.
    public let lowToHighSourceScopeID: UUID?
    /// Saved scope provenance for `highSessionID -> lowSessionID`, if scope-owned.
    /// Preserved for display/diagnostics only; never proves live scope consent.
    public let highToLowSourceScopeID: UUID?
    /// Exact sorted `.link` row IDs contributing to this saved edge.
    public let sourceRowIDs: [String]
    /// True when an active directional row coexists with an active `pair:` Messages row
    /// (for example after an older-app Add). Readers project one edge without mutating SQLite.
    public let hasRedundantMessagesRow: Bool

    /// Saved continuity data never asserts live liveness or effective runtime rights.
    public var claimsLiveRights: Bool {
        false
    }

    public init(
        lowSessionID: UUID,
        highSessionID: UUID,
        lowToHighLevel: DomainAgentSessionLinkLevel,
        highToLowLevel: DomainAgentSessionLinkLevel,
        lowToHighSourceScopeID: UUID? = nil,
        highToLowSourceScopeID: UUID? = nil,
        sourceRowIDs: [String],
        hasRedundantMessagesRow: Bool = false
    ) {
        self.lowSessionID = lowSessionID
        self.highSessionID = highSessionID
        self.lowToHighLevel = lowToHighLevel
        self.highToLowLevel = highToLowLevel
        self.lowToHighSourceScopeID = lowToHighSourceScopeID
        self.highToLowSourceScopeID = highToLowSourceScopeID
        self.sourceRowIDs = sourceRowIDs.sorted()
        self.hasRedundantMessagesRow = hasRedundantMessagesRow
    }

    enum CodingKeys: String, CodingKey {
        case lowSessionID = "low_session_id"
        case highSessionID = "high_session_id"
        case lowToHighLevel = "low_to_high_level"
        case highToLowLevel = "high_to_low_level"
        case lowToHighSourceScopeID = "low_to_high_source_scope_id"
        case highToLowSourceScopeID = "high_to_low_source_scope_id"
        case sourceRowIDs = "source_row_ids"
        case hasRedundantMessagesRow = "has_redundant_messages_row"
    }
}

/// Complete read-only projection of committed `.link` rows for external map readers.
public struct AgentsMapSavedEdgeSnapshot: Codable, Equatable, Sendable {
    /// Active saved edges, one per canonical sorted session pair, ordered by `(lowSessionID, highSessionID)`.
    public let edges: [AgentsMapSavedEdge]
    /// Committed terminal `.link` row IDs ignored as inactive (sorted).
    public let ignoredTerminalRowIDs: [String]
    /// Non-`.link`, malformed, unknown-version, unknown-level, or column-mismatched row IDs ignored fail-closed (sorted).
    public let ignoredUnknownOrInvalidRowIDs: [String]

    /// Saved snapshots never assert live liveness or effective runtime rights.
    public var claimsLiveRights: Bool {
        false
    }

    public init(
        edges: [AgentsMapSavedEdge],
        ignoredTerminalRowIDs: [String],
        ignoredUnknownOrInvalidRowIDs: [String]
    ) {
        self.edges = edges
        self.ignoredTerminalRowIDs = ignoredTerminalRowIDs.sorted()
        self.ignoredUnknownOrInvalidRowIDs = ignoredUnknownOrInvalidRowIDs.sorted()
    }

    enum CodingKeys: String, CodingKey {
        case edges
        case ignoredTerminalRowIDs = "ignored_terminal_row_ids"
        case ignoredUnknownOrInvalidRowIDs = "ignored_unknown_or_invalid_row_ids"
    }
}

/// Pure, read-only reader for committed `.link` rows from `Overseer/continuity.sqlite`.
///
/// Rules enforced:
/// - Validates every row strictly through `AgentSessionOversightIntent.decodeLink(_:)` before use.
/// - Ignores terminal rows, non-`.link` rows, unknown future schemas/levels, hybrid payloads,
///   malformed JSON, self pairs, and rows whose `owner_id`/`anchor_id` disagree with their payload.
/// - Never infers observer/target authority from `owner_id`/`anchor_id` columns (especially on `pair:` rows).
/// - Groups all active slots for the same sorted UUID pair into one `AgentsMapSavedEdge`, preserving
///   exact `sourceScopeID` provenance and contributing `sourceRowIDs` without normalizing on read.
public enum AgentsMapSavedEdgeReader {
    /// Projects an already-loaded array of committed continuity rows into canonical saved edges.
    package static func read(rows: [OverseerContinuityRow]) -> AgentsMapSavedEdgeSnapshot {
        struct PairAccumulator {
            var lowToHigh: (level: DomainAgentSessionLinkLevel, scopeID: UUID?, rowID: String)?
            var highToLow: (level: DomainAgentSessionLinkLevel, scopeID: UUID?, rowID: String)?
            var messagesRowID: String?
        }

        // Deduplicate by exact row ID keeping highest revision if duplicates appear in an external feed;
        // terminal at the winning revision stays terminal.
        var winningByID: [String: OverseerContinuityRow] = [:]
        var nonLinkRowIDs: [String] = []
        for row in rows {
            guard row.kind == .link else {
                nonLinkRowIDs.append(row.id)
                continue
            }
            if let existing = winningByID[row.id] {
                if row.revision > existing.revision || (row.revision == existing.revision && row.terminal && !existing.terminal) {
                    winningByID[row.id] = row
                }
            } else {
                winningByID[row.id] = row
            }
        }

        var pairs: [DomainAgentSessionLinkPairKey: PairAccumulator] = [:]
        var ignoredTerminal: [String] = []
        var ignoredInvalid: [String] = nonLinkRowIDs

        for row in winningByID.values.sorted(by: { $0.id < $1.id }) {
            let decoded: AgentSessionOversightIntent
            do {
                decoded = try AgentSessionOversightIntent.decodeLink(row)
            } catch {
                ignoredInvalid.append(row.id)
                continue
            }
            if row.terminal {
                ignoredTerminal.append(row.id)
                continue
            }
            guard let pairKey = decoded.pairKey else {
                ignoredInvalid.append(row.id)
                continue
            }
            var bucket = pairs[pairKey] ?? PairAccumulator()
            if decoded.isMessages {
                bucket.messagesRowID = row.id
            } else if decoded.observerSessionID == pairKey.lowID, decoded.targetSessionID == pairKey.highID {
                bucket.lowToHigh = (decoded.level, decoded.sourceScopeID, row.id)
            } else if decoded.observerSessionID == pairKey.highID, decoded.targetSessionID == pairKey.lowID {
                bucket.highToLow = (decoded.level, decoded.sourceScopeID, row.id)
            } else {
                ignoredInvalid.append(row.id)
                continue
            }
            pairs[pairKey] = bucket
        }

        let sortedKeys = pairs.keys.sorted { lhs, rhs in
            if lhs.lowID != rhs.lowID { return lhs.lowID.uuidString < rhs.lowID.uuidString }
            return lhs.highID.uuidString < rhs.highID.uuidString
        }

        let edges: [AgentsMapSavedEdge] = sortedKeys.compactMap { key in
            guard let bucket = pairs[key] else { return nil }
            let hasDirectional = bucket.lowToHigh != nil || bucket.highToLow != nil
            guard hasDirectional || bucket.messagesRowID != nil else { return nil }
            var rowIDs: [String] = []
            if let lowToHigh = bucket.lowToHigh { rowIDs.append(lowToHigh.rowID) }
            if let highToLow = bucket.highToLow { rowIDs.append(highToLow.rowID) }
            if let messagesRowID = bucket.messagesRowID { rowIDs.append(messagesRowID) }
            return AgentsMapSavedEdge(
                lowSessionID: key.lowID,
                highSessionID: key.highID,
                lowToHighLevel: bucket.lowToHigh?.level ?? .messages,
                highToLowLevel: bucket.highToLow?.level ?? .messages,
                lowToHighSourceScopeID: bucket.lowToHigh?.scopeID,
                highToLowSourceScopeID: bucket.highToLow?.scopeID,
                sourceRowIDs: rowIDs,
                hasRedundantMessagesRow: hasDirectional && bucket.messagesRowID != nil
            )
        }

        return AgentsMapSavedEdgeSnapshot(
            edges: edges,
            ignoredTerminalRowIDs: ignoredTerminal,
            ignoredUnknownOrInvalidRowIDs: ignoredInvalid
        )
    }

    /// Reads committed `.link` rows directly from a continuity store without mutating it.
    package static func read(from store: OverseerContinuityStore) throws -> AgentsMapSavedEdgeSnapshot {
        try read(rows: store.rows(kind: .link))
    }
}
