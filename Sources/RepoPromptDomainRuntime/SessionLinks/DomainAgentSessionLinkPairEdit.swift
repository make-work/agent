import Foundation

/// Capture before leaving the authority for confirmation / intent I/O. Missing slots
/// participate in equality; the epoch also detects an intervening add-then-remove.
package struct DomainAgentSessionLinkPairState: Equatable, Sendable {
    package let key: DomainAgentSessionLinkPairKey
    package let first: DomainAgentSessionLinkEndpointIdentity
    package let second: DomainAgentSessionLinkEndpointIdentity
    package let epoch: UInt64
    let runtimeID: UUID
    let firstEligibilityEpoch: UInt64
    let secondEligibilityEpoch: UInt64
    package let grants: [DomainAgentSessionLinkKey: DomainAgentSessionLinkGrant]
    package var requiresRestrictionResolution: Bool { grants.values.contains { $0.level == nil } }

    /// Legacy Manage has its own admission checks. Peer eligibility can change without
    /// changing either binding or any of the three slots. Pair edits still use full equality.
    package func matchesManageFence(_ other: Self) -> Bool {
        runtimeID == other.runtimeID && key == other.key && first == other.first && second == other.second
            && epoch == other.epoch && grants == other.grants
    }
}

package enum DomainAgentSessionLinkPairEdit: Sendable {
    /// Complete user choice. Scope-owned directions are read-only. Retire redundant
    /// neutral evidence only when a user direction, not a scope, provides permanence.
    case confirm(first: DomainAgentSessionLinkLevel, second: DomainAgentSessionLinkLevel)
    /// Additive restoration of one unscoped durable slot. Never normalize on load.
    /// For Messages either ordering resolves to the same canonical pair.
    case restore(level: DomainAgentSessionLinkLevel)
    case unlink
}

package struct DomainAgentSessionLinkPairReservation: Equatable, Sendable {
    let id: UUID
    let revision: UInt64
    package let expected: DomainAgentSessionLinkPairState
    package let additions: [DomainAgentSessionLinkPendingReservation]
    package let removals: Set<DomainAgentSessionLinkReference>
}

package struct DomainAgentSessionLinkObservationSeed: Sendable {
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    package let snapshot: DomainAgentSessionObservationSnapshot
    package let sourcePublicationSequence: UInt64
    package let runFacts: AgentRunQuietFacts?

    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity, snapshot: DomainAgentSessionObservationSnapshot,
        sourcePublicationSequence: UInt64, runFacts: AgentRunQuietFacts? = nil
    ) {
        self.endpoint = endpoint
        self.snapshot = snapshot
        self.sourcePublicationSequence = sourcePublicationSequence
        self.runFacts = runFacts
    }
}

package struct DomainAgentSessionLinkPairCommit: Sendable {
    package let state: DomainAgentSessionLinkPairState
    /// Only new observations have installation work. Neutral evidence is in state.
    package let activations: [DomainAgentSessionLinkActivation]
    package let revocations: [DomainAgentSessionLinkRevocationNotice]
}

package enum DomainAgentSessionLinkPairError: Error, Equatable {
    case unavailable, stale, restricted, scopeOwned, invalidSeed, pending
}

extension DomainAgentSessionLinkPairState {
    typealias Endpoint = DomainAgentSessionLinkEndpointIdentity
    typealias Level = DomainAgentSessionLinkLevel
    typealias Addition = (holder: Endpoint, subject: Endpoint, level: Level)

    func changes(for edit: DomainAgentSessionLinkPairEdit) throws -> ([Addition], Set<DomainAgentSessionLinkReference>) {
        if case .unlink = edit { return ([], Set(grants.values.map(\.reference))) }
        guard !requiresRestrictionResolution else { throw DomainAgentSessionLinkPairError.restricted }
        var additions: [Addition] = []
        var removals: Set<DomainAgentSessionLinkReference> = []
        let neutral = grants[.messages(key)]
        let messages: Addition = first.sessionID == key.lowID ? (first, second, .messages) : (second, first, .messages)
        switch edit {
        case .unlink: break
        case let .restore(level):
            if level == .messages {
                if neutral == nil { additions.append(messages) }
            } else if let existing = grants[.direction(holder: first.sessionID, subject: second.sessionID)] {
                guard existing.sourceScopeID == nil, existing.level == level else { throw DomainAgentSessionLinkPairError.stale }
            } else {
                additions.append((first, second, level))
            }
        case let .confirm(a, b):
            var hasUserDirection = false
            for (holder, subject, level) in [(first, second, a), (second, first, b)] {
                let existing = grants[.direction(holder: holder.sessionID, subject: subject.sessionID)]
                if existing?.sourceScopeID != nil {
                    guard existing?.level == level else { throw DomainAgentSessionLinkPairError.scopeOwned }
                    continue
                }
                if level != .messages { hasUserDirection = true }
                guard existing?.level != level else { continue }
                if let existing { removals.insert(existing.reference) }
                if level != .messages { additions.append((holder, subject, level)) }
            }
            if hasUserDirection, let neutral { removals.insert(neutral.reference) }
            if !hasUserDirection, neutral == nil { additions.append(messages) }
        }
        return (additions, removals)
    }
}
