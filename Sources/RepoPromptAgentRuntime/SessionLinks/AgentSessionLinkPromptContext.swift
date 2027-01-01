import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime

// The claim/receipt owner of the oversight subsystem.
//
// This file owns what a provider was actually sent: the agent-facing link inventory, the prompt
// epoch and eligibility that decide whether a supplement may ride on a dispatch, the immutable
// outbound claim with its passive-batch receipt (exact status rows and attention occurrence
// identities), and the store that reserves, accepts, or abandons those claims. It authors no prompt
// text. Every string and every byte-budget decision comes from `AgentSessionLinkPrompts.rendered(_:)`,
// which this file calls exactly once per claim; `AgentSessionLinkPromptComposer` only appends the
// finished fragment. Coordinates with `AgentModeViewModel+SessionLinkPrompt` (the window-local seam
// that builds render requests from live state) and `AgentSessionLinkPassiveStatusNotices` (whose
// snapshot is the input and whose receipt application is the output). Invariant: acceptance is
// occurrence-qualified — a receipt removes only what its own rendered batch named, so a stale or
// out-of-order receipt can never clear a successor occurrence.

// MARK: - Prompt inventory

/// One overseen target as the agent-facing prompt sees it.
///
/// Deliberately narrower than `DomainAgentSessionLinkInventoryItem`: link IDs, generations, and the
/// observer's own session ID are authority bookkeeping the model never needs, and only the target
/// workspace UUID is needed to build its navigation address.
package struct AgentSessionLinkPromptInventoryItem: Hashable {
    package let targetWorkspaceID: UUID?
    package let targetSessionID: UUID
    package let displayName: String?
    package let capabilityNames: [String]
    package let createdByYou: Bool
    /// Hidden exact-grant identity used only to fence passive attention delivery.
    ///
    /// It is never rendered. Fixtures may omit it, but an attention request then fails closed rather
    /// than falling back to the target UUID and accidentally surviving unlink/relink.
    package let reference: DomainAgentSessionLinkReference?

    package init(
        targetSessionID: UUID,
        displayName: String?,
        capabilityNames: [String],
        reference: DomainAgentSessionLinkReference? = nil,
        createdByYou: Bool = false,
        targetWorkspaceID: UUID? = nil
    ) {
        self.targetWorkspaceID = targetWorkspaceID
        self.targetSessionID = targetSessionID
        // Re-normalized here rather than trusted from the authority: the renderer's byte budget is
        // only meaningful if the caps hold at the exact value it renders.
        self.displayName = DomainAgentSessionLinkTextBudget.normalized(
            displayName,
            maxBytes: DomainAgentSessionLinkTextBudget.displayNameMaxBytes
        )
        self.capabilityNames = capabilityNames.sorted()
        self.reference = reference
        self.createdByYou = createdByYou
    }
}

/// One bidirectional communication counterpart row, shared by automatic prompt discovery and
/// `list view=peers`. Contains only the four allowed fields (`session_id`, sanitized `name`,
/// `your_level`, `peer_level`) — never workspace IDs, deep links, status, previews, or paths.
package struct AgentSessionLinkPromptConnectionItem: Hashable {
    package let sessionID: UUID
    package let name: String
    package let yourLevel: DomainAgentSessionLinkLevel
    package let peerLevel: DomainAgentSessionLinkLevel

    package init(
        sessionID: UUID,
        name: String?,
        yourLevel: DomainAgentSessionLinkLevel,
        peerLevel: DomainAgentSessionLinkLevel
    ) {
        self.sessionID = sessionID
        self.name = DomainAgentSessionLinkTextBudget.normalized(
            name,
            maxBytes: DomainAgentSessionLinkTextBudget.displayNameMaxBytes
        ) ?? ""
        self.yourLevel = yourLevel
        self.peerLevel = peerLevel
    }
}

/// Dual membership revision pair `(communicationRevision, outbound.linkSetRevision)` captured from
/// one authority snapshot. Ordering is component-wise: neither component may regress within an epoch.
package struct AgentSessionLinkPromptMembershipRevision: Hashable {
    package let outbound: UInt64
    package let communication: UInt64

    package init(outbound: UInt64, communication: UInt64 = 0) {
        self.outbound = outbound
        self.communication = communication
    }

    package func isNotRegressing(comparedTo other: Self) -> Bool {
        outbound >= other.outbound && communication >= other.communication
    }

    package func strictlyAdvances(over other: Self) -> Bool {
        isNotRegressing(comparedTo: other) && self != other
    }

    package func isOlderThan(_ other: Self) -> Bool {
        outbound < other.outbound || communication < other.communication
    }

    package func componentMax(with other: Self) -> Self {
        Self(
            outbound: max(outbound, other.outbound),
            communication: max(communication, other.communication)
        )
    }
}

/// The observer-scoped inventory an oversight supplement renders from.
///
/// `linkSetRevision` advances **only** when this observer's outbound grant membership changes.
/// `communicationRevision` advances **only** when this endpoint's communication membership, levels,
/// or eligibility change. Target status transitions and display-name refreshes advance neither.
package struct AgentSessionLinkPromptInventory: Hashable {
    package let observerSessionID: UUID
    package let linkSetRevision: UInt64
    /// Sorted by target UUID so two renders of the same membership are byte-identical.
    package let items: [AgentSessionLinkPromptInventoryItem]
    package let communicationRevision: UInt64
    /// Total eligible direct communication peers (may exceed `connections.count` when bounded).
    package let eligiblePeerCount: Int
    /// Bounded prefix (sorted by session UUID) of direct bidirectional communication connections.
    package let connections: [AgentSessionLinkPromptConnectionItem]
    /// Internal communication peer endpoints and supporting references (never rendered).
    package let communicationPeers: [AgentSessionLinkPassiveStatusNotices.CommunicationPeer]
    /// True when communication context is temporarily unavailable/suspended (e.g. tool disabled,
    /// Computer Use armed, restoration gate blocked, or peer temporarily ineligible) rather than
    /// genuinely ended. Keeps empty transitions classified as `.suspension` instead of `.revocation`.
    package let isCommunicationSuspended: Bool
    /// Exact restoration-blocked references already excluded when projecting this inventory, so
    /// unrelated live peers remain deliverable while a restored peer stays blocked.
    package let excludedRestoredReferences: Set<DomainAgentSessionLinkReference>

    package init(
        observerSessionID: UUID,
        linkSetRevision: UInt64,
        items: [AgentSessionLinkPromptInventoryItem],
        communicationRevision: UInt64 = 0,
        eligiblePeerCount: Int? = nil,
        connections: [AgentSessionLinkPromptConnectionItem] = [],
        communicationPeers: [AgentSessionLinkPassiveStatusNotices.CommunicationPeer] = [],
        isCommunicationSuspended: Bool = false,
        excludedRestoredReferences: Set<DomainAgentSessionLinkReference> = []
    ) {
        self.observerSessionID = observerSessionID
        self.linkSetRevision = linkSetRevision
        self.items = items.sorted { $0.targetSessionID.uuidString < $1.targetSessionID.uuidString }
        self.communicationRevision = communicationRevision
        let sortedConnections = connections.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        self.connections = sortedConnections
        self.eligiblePeerCount = max(eligiblePeerCount ?? sortedConnections.count, sortedConnections.count)
        self.communicationPeers = communicationPeers.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        self.isCommunicationSuspended = isCommunicationSuspended
        self.excludedRestoredReferences = excludedRestoredReferences
    }

    package init(
        _ inventory: DomainAgentSessionLinkInventory,
        createdByYou: (UUID) -> Bool = { _ in false },
        communicationRevision: UInt64 = 0,
        eligiblePeerCount: Int? = nil,
        connections: [AgentSessionLinkPromptConnectionItem] = [],
        communicationPeers: [AgentSessionLinkPassiveStatusNotices.CommunicationPeer] = [],
        isCommunicationSuspended: Bool = false,
        excludedRestoredReferences: Set<DomainAgentSessionLinkReference> = []
    ) {
        self.init(
            observerSessionID: inventory.sessionID,
            linkSetRevision: inventory.linkSetRevision,
            items: inventory.items.map { item in
                AgentSessionLinkPromptInventoryItem(
                    targetSessionID: item.targetSessionID,
                    displayName: item.displayName,
                    capabilityNames: item.capabilityNames,
                    reference: DomainAgentSessionLinkReference(
                        linkID: item.linkID,
                        generation: item.generation
                    ),
                    createdByYou: createdByYou(item.targetSessionID),
                    targetWorkspaceID: item.targetWorkspaceID
                )
            },
            communicationRevision: communicationRevision,
            eligiblePeerCount: eligiblePeerCount,
            connections: connections,
            communicationPeers: communicationPeers,
            isCommunicationSuspended: isCommunicationSuspended,
            excludedRestoredReferences: excludedRestoredReferences
        )
    }

    /// An observer that has never held a link. Rendering never happens from this value; it exists so
    /// a session with no published inventory has a well-defined revision to compare against.
    package static func empty(observerSessionID: UUID) -> AgentSessionLinkPromptInventory {
        AgentSessionLinkPromptInventory(
            observerSessionID: observerSessionID,
            linkSetRevision: 0,
            items: []
        )
    }

    /// Strictly outbound observation membership (`items.isEmpty`). Kept outbound-only so linked-only
    /// timers and resident lane checks never treat a peer-only link as outbound observation.
    package var isEmpty: Bool {
        items.isEmpty
    }

    package var hasConnections: Bool {
        eligiblePeerCount > 0 || !connections.isEmpty
    }

    package var hasAnyMembership: Bool {
        !items.isEmpty || hasConnections
    }

    package var membershipRevision: AgentSessionLinkPromptMembershipRevision {
        AgentSessionLinkPromptMembershipRevision(
            outbound: linkSetRevision,
            communication: communicationRevision
        )
    }
}

// MARK: - Claim epoch

/// Opaque, never-reused identifier for one epoch of one observer's claim state.
///
/// Deliberately not a counter and not the `AgentSessionLinkPromptEpoch` identity: both are reusable
/// after the store forgets an observer — a counter restarts, and an identity repeats whenever the
/// same incarnation is republished to. Only a fresh value per epoch makes a stale claim from a
/// forgotten incarnation unmatchable by construction.
package struct AgentSessionLinkPromptEpochToken: Hashable {
    private let rawValue: UUID

    package init() {
        rawValue = UUID()
    }
}

/// How a provider closes a routine wake that needs nothing. The reply is exactly `token`, with no
/// tool call; anything else is an ordinary, visible turn.
package enum AgentQuietCheckInMode: Hashable {
    case exactToken

    package static let token = "[rp:noop]"
    package static let tokenBytes = Array(token.utf8)

    /// Advances an exact byte match, allowing ASCII whitespace only outside the token.
    /// Returns nil at the first byte that cannot belong.
    package static func matchedTokenBytes(_ matched: Int, appending text: String) -> Int? {
        var matched = matched
        for byte in text.utf8 {
            if matched < tokenBytes.count, byte == tokenBytes[matched] {
                matched += 1
            } else if matched != 0, matched != tokenBytes.count {
                return nil
            } else if ![32, 9, 13, 10].contains(byte) {
                return nil
            }
        }
        return matched
    }

    package static func isExactToken(_ text: String) -> Bool {
        matchedTokenBytes(0, appending: text) == tokenBytes.count
    }

    /// Presentation only. A tool or a peer message can keep the turn visible without showing its acknowledgement.
    static func hidesReply(_ text: String, isStreaming: Bool) -> Bool {
        isStreaming ? matchedTokenBytes(0, appending: text) != nil : isExactToken(text)
    }
}

/// Exhaustive, nonlocalized identity of the **provider context** a supplement is rendered for.
///
/// Deliberately one case per `AgentProviderKind` rather than a collapsed "renders the same today"
/// grouping, and deliberately not derived from a provider's localized display name. Two things ride
/// on it: the model-visible tool reference the fragment names, and the fact that switching providers
/// rebuilds the conversation the fragment was rendered into. Both are cheaper to over-report — one
/// redundant supplement — than to miss, and the exhaustive switch below forces a new provider kind
/// to state its own answer instead of inheriting one.
package enum AgentSessionLinkPromptProviderContext: String, Hashable, CaseIterable {
    package var quietMode: AgentQuietCheckInMode? {
        switch self {
        case .antigravity, .claudeCode, .codexExec: .exactToken
        // Devin remains unsupported until its raw negative-evidence qualification closes.
        case .unselected, .claudeCodeGLM, .kimiCode, .customClaudeCompatible, .openCode, .cursor, .grokBuild, .devin: nil
        }
    }

    /// No provider has been selected for this session yet.
    case unselected
    case codexExec
    case claudeCode
    case claudeCodeGLM
    case kimiCode
    case customClaudeCompatible
    case openCode
    case cursor
    case grokBuild
    case antigravity
    case devin

    package init(agentKind: AgentProviderKind?) {
        guard let agentKind else {
            self = .unselected
            return
        }
        switch agentKind {
        case .codexExec: self = .codexExec
        case .claudeCode: self = .claudeCode
        case .claudeCodeGLM: self = .claudeCodeGLM
        case .kimiCode: self = .kimiCode
        case .customClaudeCompatible: self = .customClaudeCompatible
        case .openCode: self = .openCode
        case .cursor: self = .cursor
        case .grokBuild: self = .grokBuild
        case .antigravity: self = .antigravity
        case .devin: self = .devin
        }
    }
}

/// Identity of one observer *incarnation, provider context, and eligibility state*.
///
/// Acknowledgement bookkeeping keyed by session UUID alone is wrong three times over. An in-place
/// rebind or a reopened tab reusing the same UUID is a different agent that must be taught oversight
/// from scratch; a provider change hands the same agent a differently named tool inside a
/// reconstructed context; and an eligibility flip changes what the observer is allowed to be told at
/// an unchanged membership revision. Every one of those transitions mints a new epoch, and a claim
/// rendered in a prior epoch can never be acknowledged.
package struct AgentSessionLinkPromptEpoch: Hashable {
    /// The exact live incarnation this claim state belongs to.
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    /// Whether this incarnation may currently be told about its outbound oversight links.
    package let allowsSupplement: Bool
    /// Whether this incarnation may currently be told about its bidirectional communication peers.
    package let allowsCommunicationSupplement: Bool
    /// Which provider runtime this incarnation is currently bound to.
    package let providerContext: AgentSessionLinkPromptProviderContext
    /// The model-visible oversight tool name for `providerContext`.
    ///
    /// Carried on the epoch rather than recomputed at render time so the reference a fragment names
    /// and the reference its cache is keyed by cannot disagree.
    package let toolReference: String

    package var allowsAnySupplement: Bool {
        allowsSupplement || allowsCommunicationSupplement
    }

    /// The defaults are the exact pair `agentKind: nil` produces, so an epoch built without provider
    /// context is self-consistent rather than a mismatched discriminator/reference combination.
    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        allowsSupplement: Bool,
        allowsCommunicationSupplement: Bool? = nil,
        providerContext: AgentSessionLinkPromptProviderContext = .unselected,
        toolReference: String = MCPWindowToolName.agentSessionLink
    ) {
        self.endpoint = endpoint
        self.allowsSupplement = allowsSupplement
        self.allowsCommunicationSupplement = allowsCommunicationSupplement ?? allowsSupplement
        self.providerContext = providerContext
        self.toolReference = toolReference
    }

    /// Derives both provider-context fields from one agent kind, which is the only supported way to
    /// build them in production.
    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        allowsSupplement: Bool,
        allowsCommunicationSupplement: Bool? = nil,
        agentKind: AgentProviderKind?
    ) {
        self.init(
            endpoint: endpoint,
            allowsSupplement: allowsSupplement,
            allowsCommunicationSupplement: allowsCommunicationSupplement,
            providerContext: AgentSessionLinkPromptProviderContext(agentKind: agentKind),
            toolReference: AgentSessionLinkPrompts.toolReference(agentKind: agentKind)
        )
    }

    /// Whether `other` names the same agent *and* the same provider context, differing at most in the
    /// reversible eligibility bit.
    ///
    /// This is the line between a reset that clears acknowledgement bookkeeping and one that only
    /// retires rendered fragments: eligibility flips back, an incarnation or provider change does not.
    package func hasSameProviderIncarnation(as other: AgentSessionLinkPromptEpoch) -> Bool {
        endpoint == other.endpoint
            && providerContext == other.providerContext
            && toolReference == other.toolReference
    }
}

// MARK: - Supplement decision

/// What, if anything, the next accepted logical dispatch owes this observer **about its membership**.
///
/// Deliberately not extended with a passive-status case. Membership context and a coalesced status
/// batch can both be owed on one dispatch, so they are separate optional components of a single
/// claim rather than mutually exclusive kinds.
package enum AgentSessionLinkPromptSupplementKind: String, Hashable {
    /// The current overseen-session inventory and its usage guidance.
    case inventory
    /// The closing notice for an observer that is allowed to see its inventory and has none left:
    /// membership is genuinely empty, so the end is real and the notice may say so.
    case revocation
    /// The closing notice for an observer that is currently barred from being told about its links,
    /// with or without a membership change behind that suppressed window. Deliberately says nothing
    /// about membership: the grants behind the retracted list may or may not still exist.
    case suspension

    /// Shared closing-notice classifier used by both claim construction and wake physical dispatch.
    package static func closingKind(
        epoch: AgentSessionLinkPromptEpoch,
        inventory: AgentSessionLinkPromptInventory
    ) -> Self {
        (epoch.allowsAnySupplement && !inventory.isCommunicationSuspended) ? .revocation : .suspension
    }
}

/// Pure decision over membership revisions and current eligibility.
///
/// Kept free of view-model, authority, and provider types so the whole injection policy — including
/// the "settled membership and guidance go quiet" and "at most one final revocation" rules —
/// is a truth table rather than an integration behaviour.
///
/// Every input is a fact the caller states outright. Nothing here reconstructs *why* an inventory is
/// empty from the shape of the other arguments: the one time it did, it inferred a terminal
/// revocation from revision movement and announced the end of oversight to an observer whose
/// remaining links were live.
package enum AgentSessionLinkPromptSupplementDecision {
    /// - Parameters:
    ///   - currentRevision: this observer's live link-set membership revision.
    ///   - hasLinks: whether the **effective** inventory — what this observer may be told about — is
    ///     non-empty.
    ///   - isEligibilitySuppressed: whether this observer is currently barred from being told about
    ///     its links at all, which is the one reason an effective inventory can be empty while
    ///     authoritative membership is not. Deliberately has no default: it is the fact whose loss at
    ///     this boundary produced a terminal notice for a reversible state, and a caller that cannot
    ///     say which kind of empty it holds has no business classifying the closing notice.
    ///   - lastAcceptedRevision: the membership revision most recently acknowledged by an accepted
    ///     dispatch, or `nil` when this observer has never accepted a supplement.
    ///   - lastAcceptedHadLinks: whether that acknowledged supplement named at least one target.
    ///   - possiblyDeliveredLinkRevision: the newest revision whose link-naming fragment was handed
    ///     to a dispatch and never acknowledged, or `nil` when no such ambiguity exists. Defaults to
    ///     `nil` so a caller reasoning purely about acknowledged state reads the same truth table it
    ///     always did.
    package static func decide(
        currentRevision: UInt64,
        hasLinks: Bool,
        isEligibilitySuppressed: Bool,
        lastAcceptedRevision: UInt64?,
        lastAcceptedHadLinks: Bool,
        possiblyDeliveredLinkRevision: UInt64? = nil,
        acceptedInventoryGuidanceRevision: UInt64? = AgentSessionLinkPrompts.currentInventoryGuidanceRevision,
        currentInventoryGuidanceRevision: UInt64 = AgentSessionLinkPrompts.currentInventoryGuidanceRevision
    ) -> AgentSessionLinkPromptSupplementKind? {
        decide(
            currentRevision: AgentSessionLinkPromptMembershipRevision(outbound: currentRevision),
            hasLinks: hasLinks,
            hasOutboundLinks: hasLinks,
            hasConnections: false,
            isEligibilitySuppressed: isEligibilitySuppressed,
            lastAcceptedRevision: lastAcceptedRevision.map { AgentSessionLinkPromptMembershipRevision(outbound: $0) },
            lastAcceptedHadLinks: lastAcceptedHadLinks,
            lastAcceptedHadOutboundLinks: lastAcceptedHadLinks,
            lastAcceptedHadConnections: false,
            possiblyDeliveredLinkRevision: possiblyDeliveredLinkRevision.map { AgentSessionLinkPromptMembershipRevision(outbound: $0) },
            acceptedInventoryGuidanceRevision: acceptedInventoryGuidanceRevision,
            currentInventoryGuidanceRevision: currentInventoryGuidanceRevision
        )
    }

    package static func decide(
        currentRevision: AgentSessionLinkPromptMembershipRevision,
        hasLinks: Bool,
        hasOutboundLinks: Bool,
        hasConnections: Bool,
        isEligibilitySuppressed: Bool,
        lastAcceptedRevision: AgentSessionLinkPromptMembershipRevision?,
        lastAcceptedHadLinks: Bool,
        lastAcceptedHadOutboundLinks: Bool,
        lastAcceptedHadConnections: Bool,
        possiblyDeliveredLinkRevision: AgentSessionLinkPromptMembershipRevision? = nil,
        acceptedInventoryGuidanceRevision: UInt64? = AgentSessionLinkPrompts.currentInventoryGuidanceRevision,
        currentInventoryGuidanceRevision: UInt64 = AgentSessionLinkPrompts.currentInventoryGuidanceRevision,
        excludedRestoredReferences: Set<DomainAgentSessionLinkReference> = [],
        lastAcceptedExcludedRestoredReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> AgentSessionLinkPromptSupplementKind? {
        if let lastAcceptedRevision,
           lastAcceptedRevision == currentRevision,
           lastAcceptedHadLinks == hasLinks,
           lastAcceptedHadOutboundLinks == hasOutboundLinks,
           lastAcceptedHadConnections == hasConnections,
           lastAcceptedExcludedRestoredReferences == excludedRestoredReferences,
           !hasLinks || (acceptedInventoryGuidanceRevision ?? 0) >= currentInventoryGuidanceRevision,
           hasLinks || possiblyDeliveredLinkRevision == nil
        {
            return nil
        }
        if hasLinks { return .inventory }
        guard hasExposedLinkInventory(
            lastAcceptedRevision: lastAcceptedRevision,
            lastAcceptedHadLinks: lastAcceptedHadLinks,
            possiblyDeliveredLinkRevision: possiblyDeliveredLinkRevision
        ) else { return nil }
        return isEligibilitySuppressed ? .suspension : .revocation
    }

    private static func hasExposedLinkInventory(
        lastAcceptedRevision: AgentSessionLinkPromptMembershipRevision?,
        lastAcceptedHadLinks: Bool,
        possiblyDeliveredLinkRevision: AgentSessionLinkPromptMembershipRevision?
    ) -> Bool {
        let acknowledged = lastAcceptedHadLinks ? lastAcceptedRevision : nil
        return acknowledged != nil || possiblyDeliveredLinkRevision != nil
    }

    package static func isForwardAcknowledgement(
        lastAcceptedRevision: UInt64?,
        lastAcceptedHadLinks: Bool,
        claimRevision: UInt64,
        claimHasLinks: Bool
    ) -> Bool {
        isForwardMembershipAcknowledgement(
            lastAcceptedRevision: lastAcceptedRevision.map { AgentSessionLinkPromptMembershipRevision(outbound: $0) },
            lastAcceptedHadLinks: lastAcceptedHadLinks,
            lastAcceptedHadOutboundLinks: lastAcceptedHadLinks,
            lastAcceptedHadConnections: false,
            claimRevision: AgentSessionLinkPromptMembershipRevision(outbound: claimRevision),
            claimHasLinks: claimHasLinks,
            claimHasOutboundLinks: claimHasLinks,
            claimHasConnections: false
        )
    }

    package static func isForwardMembershipAcknowledgement(
        lastAcceptedRevision: AgentSessionLinkPromptMembershipRevision?,
        lastAcceptedHadLinks: Bool,
        lastAcceptedHadOutboundLinks: Bool,
        lastAcceptedHadConnections: Bool,
        claimRevision: AgentSessionLinkPromptMembershipRevision,
        claimHasLinks: Bool,
        claimHasOutboundLinks: Bool,
        claimHasConnections: Bool,
        lastAcceptedExcludedRestoredReferences: Set<DomainAgentSessionLinkReference> = [],
        claimExcludedRestoredReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> Bool {
        guard let lastAcceptedRevision else { return true }
        if claimRevision.strictlyAdvances(over: lastAcceptedRevision) { return true }
        guard claimRevision == lastAcceptedRevision else { return false }
        return lastAcceptedHadLinks != claimHasLinks
            || lastAcceptedHadOutboundLinks != claimHasOutboundLinks
            || lastAcceptedHadConnections != claimHasConnections
            || lastAcceptedExcludedRestoredReferences != claimExcludedRestoredReferences
    }
}

// MARK: - Outbound claim

/// What one render was asked to produce for a single logical dispatch.
///
/// Membership context and a passive status batch can both be owed on one dispatch, so this is a pair
/// of optionals rather than a single mutually exclusive kind. At least one is always present: the
/// store never calls a renderer for a dispatch that owes nothing.
package struct AgentSessionLinkPromptRenderRequest {
    /// The membership supplement owed, or `nil` when only passive status is owed.
    package let membershipKind: AgentSessionLinkPromptSupplementKind?
    /// The membership this render may name. Always the *effective* inventory.
    package let inventory: AgentSessionLinkPromptInventory
    /// The deliverable passive batch offered to this render, or `nil` when none is owed. Already
    /// fenced by the store against endpoint, eligibility, revision, and grant membership.
    package let passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot?
    /// The model-visible tool name this fragment must use, taken from the epoch that keys its cache.
    ///
    /// Handed to the renderer rather than resolved by it, so the reference a fragment names and the
    /// provider context that decides when that fragment goes stale are the same value by construction.
    package let toolReference: String
    /// How much lane-update trust guidance this render owes, decided by the store from the last
    /// revision this observer physically accepted in this provider context.
    package let laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode
    /// Initial idle-follow-up routine qualification, never a copy-emission switch on its own.
    package let routineQuietMode: AgentQuietCheckInMode?
    package let providerContext: AgentSessionLinkPromptProviderContext
    /// Exact overseer message occurrence required by a message-admitted wake, or `nil` to select
    /// the oldest eligible pending message deterministically.
    package let requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity?

    package init(
        membershipKind: AgentSessionLinkPromptSupplementKind?,
        inventory: AgentSessionLinkPromptInventory,
        passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot?,
        toolReference: String = MCPWindowToolName.agentSessionLink,
        laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode = .full,
        routineQuietMode: AgentQuietCheckInMode? = nil,
        providerContext: AgentSessionLinkPromptProviderContext = .unselected,
        requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? = nil
    ) {
        self.membershipKind = membershipKind
        self.inventory = inventory
        self.passiveNotices = passiveNotices
        self.toolReference = toolReference
        self.laneGuidanceMode = laneGuidanceMode
        self.routineQuietMode = routineQuietMode
        self.providerContext = providerContext
        self.requiredOverseerMessageOccurrence = requiredOverseerMessageOccurrence
    }
}

/// One rendered fragment plus a truthful account of what of the passive batch it actually contains.
///
/// The renderer, not the store, owns the shared byte budget, so only the renderer can identify the
/// deterministic passive subset the fragment actually contains. A receipt is minted from exactly
/// that subset; any offered rows absent from it remain queued for a later accepted delivery.
package struct AgentSessionLinkPromptRenderResult {
    /// What one render actually put in front of the model for the batch it was offered.
    ///
    /// Empty `entries` with a non-`nil` value is a real, deliverable state — the overflow-only
    /// envelope — which is why presence is modelled by the optional rather than by the entry count.
    package struct RenderedPassiveBatch: Equatable {
        /// Entries actually rendered into `fragment`, in the order they appear.
        package let entries: [AgentSessionLinkPassiveStatusNotices.PendingEntry]
        /// Attention requests actually rendered into `fragment`, including immutable occurrences.
        package let attentionRequests: [AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest]
        /// At most one overseen-session message actually rendered into `fragment`.
        package let overseerMessage: AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage?
        /// The absolute producer-side overflow watermark the rendered envelope accounted for. Never
        /// the displayed omitted delta, which cannot be acknowledged without under-counting.
        package let overflowProducedThrough: UInt64
        /// Whether the rendered envelope actually disclosed dropped, unattributed changes.
        ///
        /// Separate from `overflowProducedThrough`, and not derivable from it: the watermark is an
        /// absolute producer position that stays nonzero forever once any overflow has been
        /// acknowledged, while this says whether *this* envelope showed a nonzero omitted count.
        /// Only the renderer knows that, and only the local display sentence consumes it.
        package let includesUnattributedOverflow: Bool
        /// Whether the `<repoprompt_session_oversight_status_changes>` envelope (and its lane
        /// guidance) was actually rendered. False for a message-only render.
        package let renderedStatusEnvelope: Bool

        package init(
            entries: [AgentSessionLinkPassiveStatusNotices.PendingEntry],
            attentionRequests: [AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest] = [],
            overseerMessage: AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage? = nil,
            overflowProducedThrough: UInt64,
            includesUnattributedOverflow: Bool,
            renderedStatusEnvelope: Bool = true
        ) {
            self.entries = entries
            self.attentionRequests = attentionRequests
            self.overseerMessage = overseerMessage
            self.overflowProducedThrough = overflowProducedThrough
            self.includesUnattributedOverflow = includesUnattributedOverflow
            self.renderedStatusEnvelope = renderedStatusEnvelope
        }
    }

    package let fragment: String
    /// Typed fragment without the independent overseer message block (or `nil` if no overseer
    /// message was rendered or if the fragment had only the overseer message).
    package let fragmentWithoutOverseerMessage: String?
    /// The passive component of `fragment`, or `nil` when the render carried none at all.
    package let passiveBatch: RenderedPassiveBatch?
    package let routineQuietMode: AgentQuietCheckInMode?
    /// Exact peer session IDs rendered into `<connections>`, used to pin synchronous handoff proofs.
    package let renderedPeerSessionIDs: [UUID]
    /// Exact outbound grant references rendered into `<overseen_sessions>`, used to pin synchronous handoff proofs.
    package let renderedOutboundReferences: [DomainAgentSessionLinkReference]

    package init(
        fragment: String,
        fragmentWithoutOverseerMessage: String? = nil,
        passiveBatch: RenderedPassiveBatch? = nil,
        routineQuietMode: AgentQuietCheckInMode? = nil,
        renderedPeerSessionIDs: [UUID] = [],
        renderedOutboundReferences: [DomainAgentSessionLinkReference] = []
    ) {
        self.fragment = fragment
        self.fragmentWithoutOverseerMessage = fragmentWithoutOverseerMessage
        self.passiveBatch = passiveBatch
        self.routineQuietMode = routineQuietMode
        self.renderedPeerSessionIDs = renderedPeerSessionIDs
        self.renderedOutboundReferences = renderedOutboundReferences
    }
}

/// A rendered supplement reserved for one logical dispatch.
///
/// The claim is provider-neutral: adapters differ only in *when* they compose and *what signal*
/// counts as acceptance, never in what the fragment says.
///
/// One claim can carry a membership component, a passive status component, or both, because both can
/// be owed on the same dispatch. They are acknowledged independently and by different owners: the
/// claim store settles membership, while the bridge-owned queue settles the passive receipt.
package struct AgentSessionLinkOutboundPromptClaim: Hashable {
    /// The membership half: what this fragment told the model about its outbound and peer lists.
    package struct MembershipComponent: Hashable {
        package let linkSetRevision: UInt64
        package let communicationRevision: UInt64
        package let kind: AgentSessionLinkPromptSupplementKind
        package let hasLinks: Bool
        package let hasOutboundLinks: Bool
        package let hasConnections: Bool
        package let renderedPeerSessionIDs: [UUID]
        package let renderedOutboundReferences: [DomainAgentSessionLinkReference]
        package let excludedRestoredReferences: Set<DomainAgentSessionLinkReference>

        package var revision: AgentSessionLinkPromptMembershipRevision {
            AgentSessionLinkPromptMembershipRevision(
                outbound: linkSetRevision,
                communication: communicationRevision
            )
        }

        package init(
            linkSetRevision: UInt64,
            communicationRevision: UInt64 = 0,
            kind: AgentSessionLinkPromptSupplementKind,
            hasLinks: Bool,
            hasOutboundLinks: Bool? = nil,
            hasConnections: Bool = false,
            renderedPeerSessionIDs: [UUID] = [],
            renderedOutboundReferences: [DomainAgentSessionLinkReference] = [],
            excludedRestoredReferences: Set<DomainAgentSessionLinkReference> = []
        ) {
            self.linkSetRevision = linkSetRevision
            self.communicationRevision = communicationRevision
            self.kind = kind
            self.hasLinks = hasLinks
            self.hasOutboundLinks = hasOutboundLinks ?? (hasLinks && !hasConnections)
            self.hasConnections = hasConnections
            self.renderedPeerSessionIDs = renderedPeerSessionIDs
            self.renderedOutboundReferences = renderedOutboundReferences
            self.excludedRestoredReferences = excludedRestoredReferences
        }
    }

    /// Identity of the passive queue state one fragment was rendered *against*.
    ///
    /// Recorded even when the batch did not fit the byte budget, because it is what decides whether a
    /// retry of the same dispatch may reuse this fragment: the fragment is only current while the
    /// queue it was rendered against still is.
    package struct PassiveQueueFingerprint: Hashable {
        package let queueEpoch: UUID
        package let queueRevision: UInt64
        package let excludedRestoredReferences: Set<DomainAgentSessionLinkReference>
        package let isObservationDeliverable: Bool
        package let isCommunicationDeliverable: Bool

        package init(
            queueEpoch: UUID,
            queueRevision: UInt64,
            excludedRestoredReferences: Set<DomainAgentSessionLinkReference> = [],
            isObservationDeliverable: Bool = true,
            isCommunicationDeliverable: Bool = true
        ) {
            self.queueEpoch = queueEpoch
            self.queueRevision = queueRevision
            self.excludedRestoredReferences = excludedRestoredReferences
            self.isObservationDeliverable = isObservationDeliverable
            self.isCommunicationDeliverable = isCommunicationDeliverable
        }
    }

    /// The acknowledgement owed to the passive queue once the provider accepts this dispatch.
    ///
    /// Present only when the batch was actually rendered into `fragment`. It names the exact observer
    /// incarnation whose queue produced it, so a receipt can never be applied to a replacement.
    package struct PassiveStatusComponent: Hashable {
        package let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let receipt: AgentSessionLinkPassiveStatusNotices.Receipt
        /// Whether this immutable rendered batch actually disclosed unattributed overflow.
        ///
        /// Kept beside the receipt because the absolute overflow watermark alone cannot distinguish
        /// an overflow-bearing envelope from a later batch rendered after that watermark was already
        /// acknowledged. Auto-wake acquisition consumes this authority bit; display attribution does
        /// not become load-bearing.
        package let includesUnattributedOverflow: Bool
        /// The lane-guidance revision this fragment actually rendered.
        ///
        /// Travels in the lane component rather than in its own store so it advances at exactly the
        /// same physical-acceptance boundary as the queue receipt: a batch that failed, was
        /// abandoned, or was omitted by the byte budget acknowledges neither.
        package let guidanceRevision: UInt64
        /// Bounded local-display provenance for the transcript row an acceptance will append.
        ///
        /// Beside the receipt rather than inside it, and read-only: `Receipt` is queue authority and
        /// must keep carrying nothing but what the reducer needs to settle. Captured here, at claim
        /// construction, because this is the last point where the exact delivered batch is still
        /// immutable — by acceptance time a rename, unlink, or rebind could rewrite what any live
        /// lookup would say the turn had delivered.
        package let displayAttribution: AgentLaneUpdateDisplayAttribution?
        package var deliveredAttentionLinks: [DeliveredAttentionLink] = []
        package var deliveredOverseerMessageLinks: [DeliveredAttentionLink] = []
        package var renderedStatusEnvelope: Bool = true

        package init(
            observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
            receipt: AgentSessionLinkPassiveStatusNotices.Receipt,
            includesUnattributedOverflow: Bool,
            guidanceRevision: UInt64,
            displayAttribution: AgentLaneUpdateDisplayAttribution?,
            deliveredAttentionLinks: [DeliveredAttentionLink] = [],
            deliveredOverseerMessageLinks: [DeliveredAttentionLink] = [],
            renderedStatusEnvelope: Bool = true
        ) {
            self.observerEndpoint = observerEndpoint
            self.receipt = receipt
            self.includesUnattributedOverflow = includesUnattributedOverflow
            self.guidanceRevision = guidanceRevision
            self.displayAttribution = displayAttribution
            self.deliveredAttentionLinks = deliveredAttentionLinks
            self.deliveredOverseerMessageLinks = deliveredOverseerMessageLinks
            self.renderedStatusEnvelope = renderedStatusEnvelope
        }
    }

    package struct OverseerMessageComponent: Hashable {
        package let occurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity
        package let sourceEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
        package let renderedBytes: Int
        package let kind: AgentSessionLinkPassiveStatusNotices.MessageKind
        package let proofDirection: DomainAgentSessionCommunicationProof.Direction?
        package let sourceScopeID: UUID?
        package let membershipGeneration: UInt64?

        package var reference: DomainAgentSessionLinkReference {
            occurrence.reference
        }

        package init(
            occurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity,
            sourceEndpoint: DomainAgentSessionLinkEndpointIdentity,
            observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
            renderedBytes: Int,
            kind: AgentSessionLinkPassiveStatusNotices.MessageKind = .overseer,
            proofDirection: DomainAgentSessionCommunicationProof.Direction? = nil,
            sourceScopeID: UUID? = nil,
            membershipGeneration: UInt64? = nil
        ) {
            self.occurrence = occurrence
            self.sourceEndpoint = sourceEndpoint
            self.observerEndpoint = observerEndpoint
            self.renderedBytes = renderedBytes
            self.kind = kind
            self.proofDirection = proofDirection
            self.sourceScopeID = sourceScopeID
            self.membershipGeneration = membershipGeneration
        }
    }

    package struct DeliveredAttentionLink: Hashable {
        package let reference: DomainAgentSessionLinkReference
        package let targetSessionID: UUID

        package init(
            reference: DomainAgentSessionLinkReference,
            targetSessionID: UUID
        ) {
            self.reference = reference
            self.targetSessionID = targetSessionID
        }
    }

    package let observerSessionID: UUID
    package let dispatchID: AgentSessionLinkPromptDispatchID
    /// Store-minted, never-reused token for the incarnation/provider/eligibility epoch this fragment
    /// was rendered in. Any membership acknowledgement or abandonment carrying a superseded token is
    /// refused.
    ///
    /// A freshly minted `UUID` rather than a counter: `forget`/`retainOnly` delete an observer's whole
    /// state, so a counter would restart at the same value for the next incarnation of that session
    /// UUID and a late claim from the previous one would compare equal again.
    package let epochToken: AgentSessionLinkPromptEpochToken
    /// `nil` for a passive-only claim: nothing about membership was said, so nothing about membership
    /// may be acknowledged.
    package let membership: MembershipComponent?
    /// Present whenever a deliverable batch was offered to the renderer, even if the budget omitted
    /// it.
    package let passiveQueue: PassiveQueueFingerprint?
    /// Present only when the batch was actually rendered into `fragment`.
    package let passive: PassiveStatusComponent?
    /// The guidance mode this fragment was rendered with, or `nil` when it carried no lane batch.
    ///
    /// Recorded even when the byte budget dropped the batch, for the same reason `passiveQueue` is:
    /// it is part of what decides whether a retry of the same dispatch may reuse this fragment.
    package let laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode?
    /// Inventory wording actually rendered; nil for closing notices and passive-only claims.
    package let inventoryGuidanceRevision: UInt64?
    package let fragment: String
    /// Typed fragment without the independent overseer message block, retained so release/replay
    /// fences can strip an ineligible overseer message without string parsing or losing ordinary
    /// membership/status/attention content.
    package let fragmentWithoutOverseerMessage: String?
    /// Exact overseer message rendered in `fragment`, if any.
    package let overseerMessage: OverseerMessageComponent?
    package var localInput: AgentSessionLinkLocalInputDecoration?
    /// Exact rendered subset only; deferred rows impose no disclosure requirement.
    package var managedMetadataRequirements: [DomainAgentSessionManagedObservationRequirement] = []
    /// Committed automatic turn debit bound to this claim across reentry, fallback, and accepted replay.
    package var turnBudgetDebit: AgentSessionLinkTurnBudgetDebit?
    /// True when this claim originated from an explicit user `Wake now`, preserved across settled replay.
    package var isManualAutoWake: Bool = false

    /// Whether final provider-input release (including accepted replay) requires an async proof pass.
    package var requiresProviderInputProof: Bool {
        !managedMetadataRequirements.isEmpty
            || overseerMessage != nil
            || membership?.kind == .inventory
    }

    /// Internal recovery is baseline-only even when the original handoff disclosed optional data.
    package var baselineOnly: Self {
        var copy = self
        copy.localInput = nil
        return copy
    }

    /// Removes the rendered overseer message and its receipt while preserving any remaining
    /// membership or passive status/attention content. Returns `nil` when nothing remains.
    package var strippingOverseerMessage: Self? {
        guard overseerMessage != nil else { return self }
        let strippedPassive: PassiveStatusComponent? = passive.flatMap { current in
            let remainingReceipt = AgentSessionLinkPassiveStatusNotices.Receipt(
                queueEpoch: current.receipt.queueEpoch,
                queueRevision: current.receipt.queueRevision,
                deliveredStatuses: current.receipt.deliveredStatuses,
                deliveredAttentionOccurrences: current.receipt.deliveredAttentionOccurrences,
                deliveredOverseerMessageOccurrences: [],
                overflowProducedThrough: current.receipt.overflowProducedThrough
            )
            let hasRemaining = !remainingReceipt.deliveredStatuses.isEmpty
                || !remainingReceipt.deliveredAttentionOccurrences.isEmpty
                || current.includesUnattributedOverflow
            guard hasRemaining else { return nil }
            return PassiveStatusComponent(
                observerEndpoint: current.observerEndpoint,
                receipt: remainingReceipt,
                includesUnattributedOverflow: current.includesUnattributedOverflow,
                guidanceRevision: current.guidanceRevision,
                displayAttribution: current.displayAttribution,
                deliveredAttentionLinks: current.deliveredAttentionLinks,
                deliveredOverseerMessageLinks: [],
                renderedStatusEnvelope: current.renderedStatusEnvelope
            )
        }
        guard membership != nil || strippedPassive != nil,
              let strippedFragment = fragmentWithoutOverseerMessage,
              !strippedFragment.isEmpty
        else {
            return nil
        }
        var copy = Self(
            observerSessionID: observerSessionID,
            dispatchID: dispatchID,
            epochToken: epochToken,
            membership: membership,
            passiveQueue: passiveQueue,
            passive: strippedPassive,
            laneGuidanceMode: laneGuidanceMode,
            inventoryGuidanceRevision: inventoryGuidanceRevision,
            fragment: strippedFragment,
            fragmentWithoutOverseerMessage: nil,
            overseerMessage: nil,
            observerEndpoint: observerEndpoint,
            routineQuietMode: routineQuietMode
        )
        copy.managedMetadataRequirements = managedMetadataRequirements
        copy.turnBudgetDebit = turnBudgetDebit
        copy.isManualAutoWake = isManualAutoWake
        return copy
    }

    /// The exact observer incarnation this claim was rendered for. Acceptance never transfers its
    /// inventory or passive receipt to a successor incarnation.
    package var observerEndpoint: DomainAgentSessionLinkEndpointIdentity?
    /// Upgraded only before acquisition from current-route proof; removable until release.
    package let routineQuietMode: AgentQuietCheckInMode?

    package init(
        observerSessionID: UUID,
        dispatchID: AgentSessionLinkPromptDispatchID,
        epochToken: AgentSessionLinkPromptEpochToken,
        membership: MembershipComponent? = nil,
        passiveQueue: PassiveQueueFingerprint? = nil,
        passive: PassiveStatusComponent? = nil,
        laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode? = nil,
        inventoryGuidanceRevision: UInt64? = nil,
        fragment: String,
        fragmentWithoutOverseerMessage: String? = nil,
        overseerMessage: OverseerMessageComponent? = nil,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity? = nil,
        routineQuietMode: AgentQuietCheckInMode? = nil
    ) {
        self.observerSessionID = observerSessionID
        self.dispatchID = dispatchID
        self.epochToken = epochToken
        self.membership = membership
        self.passiveQueue = passiveQueue
        self.passive = passive
        self.laneGuidanceMode = laneGuidanceMode
        self.inventoryGuidanceRevision = inventoryGuidanceRevision
        self.fragment = fragment
        self.fragmentWithoutOverseerMessage = fragmentWithoutOverseerMessage
        self.overseerMessage = overseerMessage
        self.observerEndpoint = observerEndpoint
        self.routineQuietMode = routineQuietMode
    }

    // MARK: Membership readers

    /// The membership supplement this claim carries, or `nil` for a passive-only claim.
    package var kind: AgentSessionLinkPromptSupplementKind? {
        membership?.kind
    }

    /// The membership revision this claim was rendered against, or `nil` for a passive-only claim.
    package var linkSetRevision: UInt64? {
        membership?.linkSetRevision
    }

    /// Whether this claim's membership component named at least one target.
    ///
    /// `false` for a passive-only claim: it names sessions, but it does not hand the model an
    /// inventory, so it is not what a closing notice would be closing out.
    package var hasLinks: Bool {
        membership?.hasLinks ?? false
    }
}

// MARK: - Claim outcome

/// What the store could do for one logical dispatch.
///
/// Three cases rather than an optional because two of them are refusals that demand opposite
/// behaviour: `nothingOwed` says "send the text you already had", `requiredLaneBatchUnavailable`
/// says "make no provider call at all". A dispatch whose entire justification is the lane batch has
/// nothing to say without it, and an optional cannot express that difference.
package enum AgentSessionLinkPromptClaimOutcome: Equatable {
    case claimed(AgentSessionLinkOutboundPromptClaim)
    /// Neither component is owed. The caller dispatches its own undecorated text.
    case nothingOwed
    /// The dispatch required a lane batch the store could not hand it — revoked, already
    /// acknowledged, revision-mismatched, or dropped by the shared byte budget.
    ///
    /// Callers must abort before their physical provider call: no call, no transcript row, no error.
    /// The batch stays owed to a later dispatch.
    case requiredLaneBatchUnavailable

    package var claim: AgentSessionLinkOutboundPromptClaim? {
        guard case let .claimed(claim) = self else { return nil }
        return claim
    }

    /// Whether the caller must not make a physical provider call.
    package var mustAbortDispatch: Bool {
        self == .requiredLaneBatchUnavailable
    }
}

/// One composed provider-bound string plus what the caller owes and may do with it.
///
/// A named type rather than a tuple so `mustAbortDispatch` cannot be dropped by a call site that only
/// destructures the two fields it already knew about: adding a third tuple element would compile
/// everywhere it was ignored, which is exactly the failure this exists to prevent.
/// Captured before transport; a late callback must never infer origin from a successor slot.
package struct AgentSessionLinkDispatchContext: Equatable {
    package let dispatchID: AgentSessionLinkPromptDispatchID
    package let isPeriodic: Bool
    package let isOracleFinished: Bool
    package var markerPlacement: AgentSessionLinkHostMarkerPlacement?

    package init(dispatchID: AgentSessionLinkPromptDispatchID, isPeriodic: Bool, isOracleFinished: Bool = false) {
        self.dispatchID = dispatchID
        self.isPeriodic = isPeriodic
        self.isOracleFinished = isOracleFinished
    }
}

package struct AgentSessionLinkDecoratedProviderText {
    package var quietMarkerProducerLifetime: AgentQuietMarkerProducerLifetime?
    package var dispatchContext: AgentSessionLinkDispatchContext?
    package let text: String
    /// Acknowledge at this dispatch's own physical-acceptance signal, and only then.
    package let claim: AgentSessionLinkOutboundPromptClaim?
    /// The dispatch required a lane batch it could not be given. Make no physical provider call.
    package let mustAbortDispatch: Bool

    package init(
        quietMarkerProducerLifetime: AgentQuietMarkerProducerLifetime? = nil,
        dispatchContext: AgentSessionLinkDispatchContext? = nil,
        text: String,
        claim: AgentSessionLinkOutboundPromptClaim?,
        mustAbortDispatch: Bool
    ) {
        self.quietMarkerProducerLifetime = quietMarkerProducerLifetime
        self.dispatchContext = dispatchContext
        self.text = text
        self.claim = claim
        self.mustAbortDispatch = mustAbortDispatch
    }
}

// MARK: - Claim store

/// Ephemeral, observer-scoped claim bookkeeping for the oversight supplement.
///
/// Responsibilities, in the order the plan defines them:
/// 1. Queues persist undecorated provider text; only this store ever holds a rendered fragment.
/// 2. A retry of the same logical dispatch at an unchanged membership revision reuses its claim, so
///    the fragment is byte-equivalent across transport retries.
/// 3. A membership change before any acceptance abandons the stale unaccepted claim and renders the
///    current revision instead — a queued turn never ships enqueue-time inventory.
/// 4. Acceptance consumes the claim exactly once and acknowledges its revision.
/// 5. A failed pre-acceptance attempt leaves the still-current claim pending.
/// 6. A claim may also carry a passive status batch, whose acknowledgement this store deliberately
///    does not own — the bridge-owned queue fences its receipt on its own epoch and revision.
///
/// The pending table is explicitly bounded. A logical dispatch that fails before acceptance and is
/// never retried under the same ID leaves its claim behind, and acceptance-driven pruning only runs
/// when some *other* dispatch is eventually accepted — so without a bound and a terminal-abandon
/// rule an observer that never completes a turn could retain one rendered fragment per attempt.
///
/// Nothing here is persisted: links do not survive a restart, so neither may an owed supplement.
@AgentSessionActor
package final class AgentSessionLinkOutboundPromptClaimStore {
    /// Hard per-observer ceiling on unaccepted claims. Eviction is oldest-first: a claim that has sat
    /// unaccepted through this many later dispatches is not coming back, and the current dispatch's
    /// claim is always the one worth keeping.
    package nonisolated static let pendingClaimsPerObserverLimit = 16

    private struct ObserverState {
        var pending: [AgentSessionLinkPromptDispatchID: AgentSessionLinkOutboundPromptClaim] = [:]
        /// Insertion order of `pending`, oldest first, so the bound evicts deterministically.
        var pendingOrder: [AgentSessionLinkPromptDispatchID] = []
        var lastAcceptedRevision: AgentSessionLinkPromptMembershipRevision?
        var lastAcceptedHadLinks = false
        var lastAcceptedHadOutboundLinks = false
        var lastAcceptedHadConnections = false
        var lastAcceptedInventoryGuidanceRevision: UInt64?
        var lastAcceptedLaneGuidanceRevision: UInt64?
        var lastAcceptedExcludedRestoredReferences: Set<DomainAgentSessionLinkReference> = []
        var possiblyDeliveredLinkRevision: AgentSessionLinkPromptMembershipRevision?
        var epochToken = AgentSessionLinkPromptEpochToken()
        var epochIdentity: AgentSessionLinkPromptEpoch?
        var renderedFingerprint: ClaimFingerprint?
        var renderedResult: AgentSessionLinkPromptRenderResult?

        mutating func removePending(_ dispatchID: AgentSessionLinkPromptDispatchID) {
            guard pending.removeValue(forKey: dispatchID) != nil else { return }
            pendingOrder.removeAll { $0 == dispatchID }
        }

        mutating func setPending(_ claim: AgentSessionLinkOutboundPromptClaim) {
            if pending.updateValue(claim, forKey: claim.dispatchID) == nil {
                pendingOrder.append(claim.dispatchID)
            }
            while pendingOrder.count > AgentSessionLinkOutboundPromptClaimStore
                .pendingClaimsPerObserverLimit
            {
                let evicted = pendingOrder.removeFirst()
                pending.removeValue(forKey: evicted)
            }
        }

        mutating func rebase(to identity: AgentSessionLinkPromptEpoch) {
            guard epochIdentity != identity else { return }
            let previous = epochIdentity
            epochToken = AgentSessionLinkPromptEpochToken()
            epochIdentity = identity
            pending.removeAll()
            pendingOrder.removeAll()
            renderedFingerprint = nil
            renderedResult = nil
            guard let previous else { return }
            guard previous.hasSameProviderIncarnation(as: identity) else {
                lastAcceptedRevision = nil
                lastAcceptedHadLinks = false
                lastAcceptedHadOutboundLinks = false
                lastAcceptedHadConnections = false
                lastAcceptedInventoryGuidanceRevision = nil
                lastAcceptedLaneGuidanceRevision = nil
                lastAcceptedExcludedRestoredReferences = []
                possiblyDeliveredLinkRevision = nil
                return
            }
            if (!previous.allowsSupplement && identity.allowsSupplement)
                || (!previous.allowsCommunicationSupplement && identity.allowsCommunicationSupplement)
            {
                reoweInventoryOnRestoredEligibility()
            }
        }

        private mutating func reoweInventoryOnRestoredEligibility() {
            lastAcceptedRevision = nil
            lastAcceptedHadLinks = false
            lastAcceptedHadOutboundLinks = false
            lastAcceptedHadConnections = false
            lastAcceptedExcludedRestoredReferences = []
        }

        mutating func recordPossibleDelivery(of claim: AgentSessionLinkOutboundPromptClaim) {
            guard let membership = claim.membership, membership.hasLinks else { return }
            let current = membership.revision
            possiblyDeliveredLinkRevision = possiblyDeliveredLinkRevision.map { $0.componentMax(with: current) } ?? current
        }

        mutating func retirePending(olderThan revision: AgentSessionLinkPromptMembershipRevision) {
            guard pendingOrder.contains(where: { Self.isStale(pending[$0], olderThan: revision) })
            else { return }
            pendingOrder.removeAll { dispatchID in
                guard let claim = pending[dispatchID] else { return true }
                guard Self.isStale(claim, olderThan: revision) else { return false }
                pending.removeValue(forKey: dispatchID)
                return true
            }
        }

        private static func isStale(
            _ claim: AgentSessionLinkOutboundPromptClaim?,
            olderThan revision: AgentSessionLinkPromptMembershipRevision
        ) -> Bool {
            guard let membershipRevision = claim?.membership?.revision else { return false }
            return membershipRevision.isOlderThan(revision)
        }
    }

    private struct ClaimFingerprint: Hashable {
        let membershipRevision: AgentSessionLinkPromptMembershipRevision?
        let membershipKind: AgentSessionLinkPromptSupplementKind?
        let hasOutboundLinks: Bool
        let hasConnections: Bool
        let excludedRestoredReferences: Set<DomainAgentSessionLinkReference>
        let passiveQueue: AgentSessionLinkOutboundPromptClaim.PassiveQueueFingerprint?
        let laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode?
        let inventoryGuidanceRevision: UInt64?
        let routineQuietMode: AgentQuietCheckInMode?
        let requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity?
        let allowsOverseerMessages: Bool
        let allowsPeerMessages: Bool
        let allowedOverseerMessageSourceSessionID: UUID?

        init(
            membershipKind: AgentSessionLinkPromptSupplementKind?,
            inventory: AgentSessionLinkPromptInventory,
            passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot?,
            laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode?,
            inventoryGuidanceRevision: UInt64?,
            routineQuietMode: AgentQuietCheckInMode?,
            requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? = nil,
            allowsOverseerMessages: Bool = true,
            allowsPeerMessages: Bool = true,
            allowedOverseerMessageSourceSessionID: UUID? = nil
        ) {
            membershipRevision = membershipKind == nil ? nil : inventory.membershipRevision
            self.membershipKind = membershipKind
            hasOutboundLinks = membershipKind != nil && !inventory.isEmpty
            hasConnections = membershipKind != nil && inventory.hasConnections
            excludedRestoredReferences = inventory.excludedRestoredReferences
            passiveQueue = passiveNotices.map {
                AgentSessionLinkOutboundPromptClaim.PassiveQueueFingerprint(
                    queueEpoch: $0.queueEpoch,
                    queueRevision: $0.queueRevision,
                    excludedRestoredReferences: inventory.excludedRestoredReferences,
                    isObservationDeliverable: $0.isDeliverable,
                    isCommunicationDeliverable: $0.isCommunicationDeliverable
                )
            }
            self.laneGuidanceMode = laneGuidanceMode
            self.inventoryGuidanceRevision = inventoryGuidanceRevision
            self.routineQuietMode = routineQuietMode
            self.requiredOverseerMessageOccurrence = requiredOverseerMessageOccurrence
            self.allowsOverseerMessages = allowsOverseerMessages
            self.allowsPeerMessages = allowsPeerMessages
            self.allowedOverseerMessageSourceSessionID = allowedOverseerMessageSourceSessionID
        }

        init(
            _ claim: AgentSessionLinkOutboundPromptClaim,
            requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? = nil,
            allowsOverseerMessages: Bool = true,
            allowsPeerMessages: Bool = true,
            allowedOverseerMessageSourceSessionID: UUID? = nil
        ) {
            membershipRevision = claim.membership?.revision
            membershipKind = claim.membership?.kind
            hasOutboundLinks = claim.membership?.hasOutboundLinks ?? false
            hasConnections = claim.membership?.hasConnections ?? false
            excludedRestoredReferences = claim.membership?.excludedRestoredReferences
                ?? claim.passiveQueue?.excludedRestoredReferences
                ?? []
            passiveQueue = claim.passiveQueue
            laneGuidanceMode = claim.laneGuidanceMode
            inventoryGuidanceRevision = claim.inventoryGuidanceRevision
            routineQuietMode = claim.routineQuietMode
            self.requiredOverseerMessageOccurrence = requiredOverseerMessageOccurrence
            self.allowsOverseerMessages = allowsOverseerMessages
            self.allowsPeerMessages = allowsPeerMessages
            self.allowedOverseerMessageSourceSessionID = allowedOverseerMessageSourceSessionID
        }
    }

    private var states: [UUID: ObserverState] = [:]

    package init() {}

    /// Reserves (or reuses) the supplement owed to `epoch.endpoint` for one logical dispatch.
    ///
    /// - Parameters:
    ///   - epoch: the caller's exact incarnation, provider context, and current eligibility. A
    ///     transition in any of them mints a new epoch, which retires every fragment rendered for the
    ///     previous one.
    ///   - passiveNotices: the observer's latest published passive queue, if any. Fenced here rather
    ///     than at the call site so every condition that may join a status batch to a dispatch is one
    ///     truth table.
    ///   - locationLabelsByReference: a transient local-display snapshot from the exact observer
    ///     endpoint. It may decorate accepted attribution but never participates in rendering, claim
    ///     identity, provider content, or the passive receipt.
    /// - Returns: `.nothingOwed` when neither component is owed — callers send undecorated text —
    ///   or `.requiredLaneBatchUnavailable` when an auto-wake dispatch could not be given its lane
    ///   batch, which callers must never turn into a physical provider call.
    ///
    /// An auto-wake dispatch — identified by its reserved dispatch-ID family, not by a caller-supplied
    /// flag — *requires* the lane batch, because that content is the entire justification for the
    /// turn. The requirement is therefore a property of the dispatch identity itself and travels with
    /// the claim through every retry and every provider family.
    ///
    /// Classification is by family rather than by "carries a parsed wake ID" so a malformed
    /// reserved-family value fails closed. Testing for a parsed ID would let such a value present
    /// itself as an ordinary dispatch and be granted a claim with no lane batch at all — which is the
    /// empty system-only turn this fence exists to prevent.
    ///
    /// The two refusals are separate cases rather than one `nil` precisely because they demand
    /// opposite behaviour from the caller: one means "send the text you already had", the other means
    /// "send nothing at all". Collapsing them is what let a budget omission or a queue race start an
    /// empty system-only turn.
    package func claimOutcome(
        dispatchID: AgentSessionLinkPromptDispatchID,
        epoch: AgentSessionLinkPromptEpoch,
        inventory: AgentSessionLinkPromptInventory,
        passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot? = nil,
        locationLabelsByReference: [DomainAgentSessionLinkReference: String] = [:],
        allowsClaimlessAutoWake: Bool = false,
        routineQuietMode: AgentQuietCheckInMode? = nil,
        requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? = nil,
        allowsOverseerMessages: Bool = true,
        allowsPeerMessages: Bool = true,
        allowedOverseerMessageSourceSessionID: UUID? = nil,
        isManualAutoWake: Bool = false,
        decorateLocalInputs: (AgentSessionLinkPromptRenderResult) -> AgentSessionLinkLocalInputDecoration? = { _ in nil },
        inventoryGuidanceRevision: UInt64 = AgentSessionLinkPrompts.currentInventoryGuidanceRevision,
        render: (AgentSessionLinkPromptRenderRequest) -> AgentSessionLinkPromptRenderResult
    ) -> AgentSessionLinkPromptClaimOutcome {
        let requiresLaneBatch = dispatchID.isAutoWakeFamily && !(allowsClaimlessAutoWake && dispatchID.autoWakeID != nil)
        // Every refusal below means "send undecorated" for an ordinary dispatch and "do not dispatch"
        // for a wake, so the mapping is decided once here instead of being restated — and possibly
        // forgotten — at each exit.
        let refused: AgentSessionLinkPromptClaimOutcome = requiresLaneBatch
            ? .requiredLaneBatchUnavailable
            : .nothingOwed
        let observerSessionID = inventory.observerSessionID
        // Fail closed on a mismatched pairing rather than filing one incarnation's claim under
        // another session's state.
        guard epoch.endpoint.sessionID == observerSessionID else { return refused }
        var state = states[observerSessionID] ?? ObserverState()
        defer { states[observerSessionID] = state }

        state.rebase(to: epoch)
        state.retirePending(olderThan: inventory.membershipRevision)

        let membershipKind = AgentSessionLinkPromptSupplementDecision.decide(
            currentRevision: inventory.membershipRevision,
            hasLinks: inventory.hasAnyMembership,
            hasOutboundLinks: !inventory.isEmpty,
            hasConnections: inventory.hasConnections,
            isEligibilitySuppressed: AgentSessionLinkPromptSupplementKind.closingKind(
                epoch: epoch,
                inventory: inventory
            ) == .suspension,
            lastAcceptedRevision: state.lastAcceptedRevision,
            lastAcceptedHadLinks: state.lastAcceptedHadLinks,
            lastAcceptedHadOutboundLinks: state.lastAcceptedHadOutboundLinks,
            lastAcceptedHadConnections: state.lastAcceptedHadConnections,
            possiblyDeliveredLinkRevision: state.possiblyDeliveredLinkRevision,
            acceptedInventoryGuidanceRevision: state.lastAcceptedInventoryGuidanceRevision,
            currentInventoryGuidanceRevision: inventoryGuidanceRevision,
            excludedRestoredReferences: inventory.excludedRestoredReferences,
            lastAcceptedExcludedRestoredReferences: state.lastAcceptedExcludedRestoredReferences
        )
        let passiveBatch = Self.deliverablePassiveBatch(
            passiveNotices,
            epoch: epoch,
            inventory: inventory,
            allowsOverseerMessages: allowsOverseerMessages,
            allowsPeerMessages: allowsPeerMessages,
            allowedOverseerMessageSourceSessionID: allowedOverseerMessageSourceSessionID
        )
        guard membershipKind != nil || passiveBatch != nil else {
            // Nothing owed: drop any claim still parked against this dispatch so a superseded
            // fragment can never be picked up by a later attempt.
            state.removePending(dispatchID)
            return refused
        }
        guard !requiresLaneBatch || passiveBatch != nil else {
            // The lane content a wake exists to deliver was revoked, already acknowledged, or fenced
            // out between scheduling and dispatch. Park nothing and record nothing: any still-valid
            // membership stays owed to a natural future turn.
            state.removePending(dispatchID)
            return .requiredLaneBatchUnavailable
        }

        let laneGuidanceMode: AgentSessionLinkPrompts.LaneGuidanceMode? = passiveBatch.map { _ in
            state.lastAcceptedLaneGuidanceRevision == AgentSessionLinkPrompts
                .currentLaneGuidanceRevision ? .reminder : .full
        }
        let routineQuietMode = dispatchID.autoWakeID != nil && routineQuietMode == epoch.providerContext.quietMode
            ? routineQuietMode : nil
        let fingerprint = ClaimFingerprint(
            membershipKind: membershipKind,
            inventory: inventory,
            passiveNotices: passiveBatch,
            laneGuidanceMode: laneGuidanceMode,
            inventoryGuidanceRevision: membershipKind == .inventory ? inventoryGuidanceRevision : nil,
            routineQuietMode: routineQuietMode,
            requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
            allowsOverseerMessages: allowsOverseerMessages,
            allowsPeerMessages: allowsPeerMessages,
            allowedOverseerMessageSourceSessionID: allowedOverseerMessageSourceSessionID
        )

        if let existing = state.pending[dispatchID],
           ClaimFingerprint(
               existing,
               requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
               allowsOverseerMessages: allowsOverseerMessages,
               allowsPeerMessages: allowsPeerMessages,
               allowedOverseerMessageSourceSessionID: allowedOverseerMessageSourceSessionID
           ) == fingerprint,
           allowsOverseerMessages || existing.overseerMessage == nil,
           allowsPeerMessages || existing.overseerMessage?.kind != .peer,
           allowedOverseerMessageSourceSessionID == nil
           || existing.overseerMessage == nil
           || existing.overseerMessage?.sourceEndpoint.sessionID == allowedOverseerMessageSourceSessionID,
           requiredOverseerMessageOccurrence == nil || existing.overseerMessage?.occurrence == requiredOverseerMessageOccurrence
        {
            state.recordPossibleDelivery(of: existing)
            return .claimed(existing)
        }

        // One rendered result per fingerprint, shared by reference across every dispatch that owes
        // it, so the pending table's cost is its entry count rather than its entry count times the
        // fragment size.
        let rendered: AgentSessionLinkPromptRenderResult
        if state.renderedFingerprint == fingerprint, let cached = state.renderedResult {
            rendered = cached
        } else {
            rendered = render(AgentSessionLinkPromptRenderRequest(
                membershipKind: membershipKind,
                inventory: inventory,
                passiveNotices: passiveBatch,
                toolReference: epoch.toolReference,
                laneGuidanceMode: laneGuidanceMode ?? .full,
                routineQuietMode: routineQuietMode,
                providerContext: epoch.providerContext,
                requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence
            ))
            state.renderedFingerprint = fingerprint
            state.renderedResult = rendered
        }
        guard !requiresLaneBatch || rendered.passiveBatch != nil else {
            if routineQuietMode != nil, let reserved = state.pending[dispatchID],
               ClaimFingerprint(
                   reserved,
                   requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
                   allowsOverseerMessages: allowsOverseerMessages,
                   allowsPeerMessages: allowsPeerMessages,
                   allowedOverseerMessageSourceSessionID: allowedOverseerMessageSourceSessionID
               ) == ClaimFingerprint(
                   membershipKind: membershipKind, inventory: inventory, passiveNotices: passiveBatch,
                   laneGuidanceMode: laneGuidanceMode, inventoryGuidanceRevision: fingerprint.inventoryGuidanceRevision,
                   routineQuietMode: nil,
                   requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
                   allowsOverseerMessages: allowsOverseerMessages,
                   allowsPeerMessages: allowsPeerMessages,
                   allowedOverseerMessageSourceSessionID: allowedOverseerMessageSourceSessionID
               )
            {
                // An optional hint cannot destroy the same valid ordinary reservation.
                state.recordPossibleDelivery(of: reserved)
                return .claimed(reserved)
            }
            // Membership consumed the shared byte budget. Starting a wake on a membership-only turn
            // would spend the observer's one automatic follow-up on content it did not need, so abort
            // and leave the lane batch owed.
            state.removePending(dispatchID)
            return .requiredLaneBatchUnavailable
        }

        let effectiveRoutineQuietCheckIn = rendered.passiveBatch?.attentionRequests.isEmpty == true
            && rendered.passiveBatch?.overseerMessage == nil
            && rendered.routineQuietMode == routineQuietMode ? routineQuietMode : nil
        let reuseFingerprint = ClaimFingerprint(
            membershipKind: membershipKind, inventory: inventory, passiveNotices: passiveBatch,
            laneGuidanceMode: laneGuidanceMode,
            inventoryGuidanceRevision: fingerprint.inventoryGuidanceRevision,
            routineQuietMode: effectiveRoutineQuietCheckIn,
            requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
            allowsOverseerMessages: allowsOverseerMessages,
            allowsPeerMessages: allowsPeerMessages,
            allowedOverseerMessageSourceSessionID: allowedOverseerMessageSourceSessionID
        )
        if let existing = state.pending[dispatchID],
           ClaimFingerprint(
               existing,
               requiredOverseerMessageOccurrence: requiredOverseerMessageOccurrence,
               allowsOverseerMessages: allowsOverseerMessages,
               allowsPeerMessages: allowsPeerMessages,
               allowedOverseerMessageSourceSessionID: allowedOverseerMessageSourceSessionID
           ) == reuseFingerprint,
           allowsOverseerMessages || existing.overseerMessage == nil,
           allowsPeerMessages || existing.overseerMessage?.kind != .peer,
           allowedOverseerMessageSourceSessionID == nil
           || existing.overseerMessage == nil
           || existing.overseerMessage?.sourceEndpoint.sessionID == allowedOverseerMessageSourceSessionID,
           requiredOverseerMessageOccurrence == nil || existing.overseerMessage?.occurrence == requiredOverseerMessageOccurrence
        {
            state.recordPossibleDelivery(of: existing)
            return .claimed(existing)
        }

        // The renderer is the authority on visible membership: the receipt names exactly its chosen
        // subset, so deferred offered rows stay queued while accepted visible rows can make progress.
        var passiveComponent: AgentSessionLinkOutboundPromptClaim.PassiveStatusComponent?
        var overseerMessageComponent: AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent?
        if let passiveBatch, let renderedPassive = rendered.passiveBatch {
            let deliveredMessages = renderedPassive.overseerMessage.map { [$0] } ?? []
            if let message = renderedPassive.overseerMessage {
                overseerMessageComponent = AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent(
                    occurrence: message.occurrence,
                    sourceEndpoint: message.sourceEndpoint,
                    observerEndpoint: message.observerEndpoint,
                    renderedBytes: AgentSessionLinkPrompts.overseerMessageBlock(message).utf8.count,
                    kind: message.kind,
                    proofDirection: message.proofDirection,
                    sourceScopeID: message.sourceScopeID,
                    membershipGeneration: message.membershipGeneration
                )
            }
            passiveComponent = AgentSessionLinkOutboundPromptClaim.PassiveStatusComponent(
                observerEndpoint: epoch.endpoint,
                receipt: AgentSessionLinkPassiveStatusNotices.Receipt(
                    queueEpoch: passiveBatch.queueEpoch,
                    queueRevision: passiveBatch.queueRevision,
                    deliveredStatuses: renderedPassive.entries.map(
                        AgentSessionLinkPassiveStatusNotices.DeliveredStatus.init
                    ),
                    deliveredAttentionOccurrences: renderedPassive.attentionRequests.map(\.occurrence),
                    deliveredOverseerMessageOccurrences: deliveredMessages.map(\.occurrence),
                    overflowProducedThrough: renderedPassive.overflowProducedThrough
                ),
                includesUnattributedOverflow: renderedPassive.includesUnattributedOverflow,
                guidanceRevision: AgentSessionLinkPrompts.currentLaneGuidanceRevision,
                // Reference, order, and task come from the rendered entries, so this names the lanes
                // actually delivered — snoozed and unselected hitchhikers included. The optional
                // location prefix is the exact-reference UI snapshot captured for this claim only.
                displayAttribution: AgentLaneUpdateDisplayAttribution.make(
                    renderedEntries: renderedPassive.entries,
                    includesUnattributedOverflow: renderedPassive.includesUnattributedOverflow,
                    locationLabelsByReference: locationLabelsByReference
                ),
                deliveredAttentionLinks: renderedPassive.attentionRequests.map {
                    .init(reference: $0.reference, targetSessionID: $0.targetSessionID)
                },
                deliveredOverseerMessageLinks: deliveredMessages.map {
                    .init(reference: $0.reference, targetSessionID: $0.sourceSessionID)
                },
                renderedStatusEnvelope: renderedPassive.renderedStatusEnvelope
            )
        }

        var claim = AgentSessionLinkOutboundPromptClaim(
            observerSessionID: observerSessionID,
            dispatchID: dispatchID,
            epochToken: state.epochToken,
            membership: membershipKind.map {
                AgentSessionLinkOutboundPromptClaim.MembershipComponent(
                    linkSetRevision: inventory.linkSetRevision,
                    communicationRevision: inventory.communicationRevision,
                    kind: $0,
                    hasLinks: inventory.hasAnyMembership,
                    hasOutboundLinks: !inventory.isEmpty,
                    hasConnections: inventory.hasConnections,
                    renderedPeerSessionIDs: rendered.renderedPeerSessionIDs,
                    renderedOutboundReferences: rendered.renderedOutboundReferences,
                    excludedRestoredReferences: inventory.excludedRestoredReferences
                )
            },
            passiveQueue: fingerprint.passiveQueue,
            passive: passiveComponent,
            laneGuidanceMode: laneGuidanceMode,
            inventoryGuidanceRevision: fingerprint.inventoryGuidanceRevision,
            fragment: rendered.fragment,
            fragmentWithoutOverseerMessage: rendered.fragmentWithoutOverseerMessage,
            overseerMessage: overseerMessageComponent,
            observerEndpoint: epoch.endpoint,
            routineQuietMode: effectiveRoutineQuietCheckIn
        )
        if let reserved = state.pending[dispatchID], reserved.routineQuietMode == nil,
           claim.routineQuietMode != nil, reserved.passiveQueue == claim.passiveQueue,
           reserved.membership == claim.membership, reserved.passive != claim.passive
        {
            // The hint may spend spare budget, never replace an already reserved receipt.
            state.recordPossibleDelivery(of: reserved)
            return .claimed(reserved)
        }
        if let batch = rendered.passiveBatch {
            var seen: Set<DomainAgentSessionManagedObservationRequirement> = []
            let offered = batch.entries.filter { $0.managedMetadata != nil }.map {
                DomainAgentSessionManagedObservationRequirement(reference: $0.reference, target: $0.targetEndpoint)
            } + batch.attentionRequests.filter { $0.managedMetadata != nil }.map {
                DomainAgentSessionManagedObservationRequirement(reference: $0.reference, target: $0.targetEndpoint)
            }
            claim.managedMetadataRequirements = offered.filter { seen.insert($0).inserted }
        }
        claim.localInput = decorateLocalInputs(rendered)
        claim.isManualAutoWake = isManualAutoWake || (state.pending[dispatchID]?.isManualAutoWake == true)
        if let previousDebit = state.pending[dispatchID]?.turnBudgetDebit,
           previousDebit.logicalDispatchID == dispatchID.rawValue
        {
            claim.turnBudgetDebit = previousDebit
        }
        state.setPending(claim)
        // Recorded at hand-off, not at dispatch: the store never learns whether the caller's transport
        // succeeded, so this is the only point where the possibility is knowable at all.
        state.recordPossibleDelivery(of: claim)
        return .claimed(claim)
    }

    package func isPending(_ claim: AgentSessionLinkOutboundPromptClaim) -> Bool {
        states[claim.observerSessionID]?.pending[claim.dispatchID] == claim
    }

    /// Binds a committed turn-budget debit onto the exact pending claim so reentry, fallback, and
    /// accepted recovery share one debit without double-charging or substituting causes.
    @discardableResult
    package func attachTurnBudgetDebit(
        _ debit: AgentSessionLinkTurnBudgetDebit,
        to claim: AgentSessionLinkOutboundPromptClaim
    ) -> AgentSessionLinkOutboundPromptClaim? {
        guard var state = states[claim.observerSessionID],
              state.epochToken == claim.epochToken,
              var current = state.pending[claim.dispatchID],
              current == claim
        else { return nil }
        current.turnBudgetDebit = debit
        state.pending[claim.dispatchID] = current
        states[claim.observerSessionID] = state
        return current
    }

    /// A refused write has no acceptance revision. Only its original pending baseline is eligible.
    package func canRetryPendingClaim(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        context: AgentSessionLinkPromptContext,
        allowsOverseerMessages: Bool = true,
        allowsPeerMessages: Bool = true,
        allowedOverseerMessageSourceSessionID: UUID? = nil
    ) -> Bool {
        guard let state = states[claim.observerSessionID], state.epochIdentity == context.epoch,
              state.epochToken == claim.epochToken, isPending(claim),
              context.inventory.observerSessionID == claim.observerSessionID else { return false }
        if !allowsOverseerMessages, claim.overseerMessage != nil { return false }
        if !allowsPeerMessages, claim.overseerMessage?.kind == .peer { return false }
        if let allowedOverseerMessageSourceSessionID,
           let message = claim.overseerMessage,
           message.sourceEndpoint.sessionID != allowedOverseerMessageSourceSessionID
        { return false }
        if let membership = claim.membership,
           membership.revision != context.inventory.membershipRevision
           || membership.hasLinks != context.inventory.hasAnyMembership
           || membership.hasOutboundLinks != !context.inventory.isEmpty
           || membership.hasConnections != context.inventory.hasConnections
           || membership.excludedRestoredReferences != context.inventory.excludedRestoredReferences
        { return false }
        guard let queue = claim.passiveQueue else { return true }
        guard let snapshot = Self.deliverablePassiveBatch(
            context.passiveNotices,
            epoch: context.epoch,
            inventory: context.inventory,
            allowsOverseerMessages: allowsOverseerMessages,
            allowsPeerMessages: allowsPeerMessages,
            allowedOverseerMessageSourceSessionID: allowedOverseerMessageSourceSessionID
        ),
            snapshot.queueEpoch == queue.queueEpoch,
            queue.excludedRestoredReferences == context.inventory.excludedRestoredReferences,
            queue.isObservationDeliverable == snapshot.isDeliverable,
            queue.isCommunicationDeliverable == snapshot.isCommunicationDeliverable
        else { return false }
        if snapshot.queueRevision == queue.queueRevision {
            // Even at an unchanged queue revision, every surviving receipt in the rendered claim
            // must still be present in the filtered deliverable batch (so excluding or revoking
            // one lane while another survives can never reuse stale observation bytes).
            guard let passive = claim.passive else { return true }
            if passive.includesUnattributedOverflow,
               !snapshot.isDeliverable || snapshot.unacknowledgedOverflowCount == 0
            {
                return false
            }
            let statusesSurvive = passive.receipt.deliveredStatuses.allSatisfy { delivered in
                snapshot.entries.contains {
                    $0.reference == delivered.reference
                        && $0.targetEndpoint == delivered.targetEndpoint
                        && $0.changeSequence == delivered.changeSequence
                }
            }
            let attentionSurvives = passive.receipt.deliveredAttentionOccurrences.allSatisfy { delivered in
                snapshot.attentionRequests.contains { $0.occurrence == delivered }
            }
            let messagesSurvive = passive.receipt.deliveredOverseerMessageOccurrences.allSatisfy { delivered in
                snapshot.overseerMessages.contains { $0.occurrence == delivered }
            }
            return statusesSurvive && attentionSurvives && messagesSurvive
        }
        // A newer correction can advance an existing status. Keep only the old receipt and
        // only while the same links and target incarnations are still pending.
        guard let passive = claim.passive, !passive.includesUnattributedOverflow,
              passive.receipt.deliveredAttentionOccurrences.isEmpty,
              passive.receipt.deliveredOverseerMessageOccurrences.isEmpty else { return false }
        return passive.receipt.deliveredStatuses.allSatisfy { delivered in
            snapshot.entries.contains { $0.reference == delivered.reference && $0.targetEndpoint == delivered.targetEndpoint }
        }
    }

    /// Optional-returning form for the dispatches that cannot fail closed.
    ///
    /// Every ordinary provider dispatch treats "nothing owed" and "could not render" identically, so
    /// keeping this wrapper stops the typed outcome from leaking into call sites that have no
    /// decision to make with it. A wake never uses it: its refusal is exactly the case this erases.
    package func claim(
        dispatchID: AgentSessionLinkPromptDispatchID,
        epoch: AgentSessionLinkPromptEpoch,
        inventory: AgentSessionLinkPromptInventory,
        passiveNotices: AgentSessionLinkPassiveStatusNotices.Snapshot? = nil,
        locationLabelsByReference: [DomainAgentSessionLinkReference: String] = [:],
        inventoryGuidanceRevision: UInt64 = AgentSessionLinkPrompts.currentInventoryGuidanceRevision,
        routineQuietMode: AgentQuietCheckInMode? = nil,
        render: (AgentSessionLinkPromptRenderRequest) -> AgentSessionLinkPromptRenderResult
    ) -> AgentSessionLinkOutboundPromptClaim? {
        claimOutcome(
            dispatchID: dispatchID,
            epoch: epoch,
            inventory: inventory,
            passiveNotices: passiveNotices,
            locationLabelsByReference: locationLabelsByReference,
            routineQuietMode: routineQuietMode,
            inventoryGuidanceRevision: inventoryGuidanceRevision,
            render: render
        ).claim
    }

    /// Whether an already-accepted claim is still safe to reattach to the same physical dispatch.
    ///
    /// Managed-auth recovery is the only caller: it must replay byte-identical provider input when the
    /// accepted membership is unchanged, but must not resurrect a fragment after the live prompt
    /// context was withheld or moved. This is a predicate over existing authority only — it neither
    /// reserves a claim nor advances acknowledgement state.
    package func canReuseAcceptedClaim(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        dispatchID: AgentSessionLinkPromptDispatchID,
        epoch: AgentSessionLinkPromptEpoch,
        inventory: AgentSessionLinkPromptInventory
    ) -> Bool {
        let observerSessionID = inventory.observerSessionID
        let hasLinks = inventory.hasAnyMembership
        let hasOutboundLinks = !inventory.isEmpty
        let hasConnections = inventory.hasConnections
        guard epoch.endpoint.sessionID == observerSessionID,
              claim.observerSessionID == observerSessionID,
              claim.dispatchID == dispatchID,
              let state = states[observerSessionID],
              state.epochIdentity == epoch,
              state.epochToken == claim.epochToken,
              state.lastAcceptedRevision == inventory.membershipRevision,
              state.lastAcceptedHadLinks == hasLinks,
              state.lastAcceptedHadOutboundLinks == hasOutboundLinks,
              state.lastAcceptedHadConnections == hasConnections,
              state.lastAcceptedExcludedRestoredReferences == inventory.excludedRestoredReferences
        else {
            return false
        }
        if let passive = claim.passive, !inventory.excludedRestoredReferences.isEmpty {
            let excluded = inventory.excludedRestoredReferences
            if passive.receipt.deliveredStatuses.contains(where: { excluded.contains($0.reference) })
                || passive.deliveredAttentionLinks.contains(where: { excluded.contains($0.reference) })
                || passive.deliveredOverseerMessageLinks.contains(where: { excluded.contains($0.reference) })
            {
                return false
            }
        }
        guard let membership = claim.membership else { return true }
        if membership.kind == .inventory,
           state.lastAcceptedInventoryGuidanceRevision != claim.inventoryGuidanceRevision
           || claim.inventoryGuidanceRevision != AgentSessionLinkPrompts.currentInventoryGuidanceRevision
        {
            return false
        }
        let expectedKind: AgentSessionLinkPromptSupplementKind = hasLinks
            ? .inventory
            : .closingKind(epoch: epoch, inventory: inventory)
        return membership == AgentSessionLinkOutboundPromptClaim.MembershipComponent(
            linkSetRevision: inventory.linkSetRevision,
            communicationRevision: inventory.communicationRevision,
            kind: expectedKind,
            hasLinks: hasLinks,
            hasOutboundLinks: hasOutboundLinks,
            hasConnections: hasConnections,
            renderedPeerSessionIDs: membership.renderedPeerSessionIDs,
            renderedOutboundReferences: membership.renderedOutboundReferences,
            excludedRestoredReferences: inventory.excludedRestoredReferences
        )
    }

    private static func deliverablePassiveBatch(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot?,
        epoch: AgentSessionLinkPromptEpoch,
        inventory: AgentSessionLinkPromptInventory,
        allowsOverseerMessages: Bool = true,
        allowsPeerMessages: Bool = true,
        allowedOverseerMessageSourceSessionID: UUID? = nil
    ) -> AgentSessionLinkPassiveStatusNotices.Snapshot? {
        guard let snapshot,
              epoch.allowsAnySupplement,
              snapshot.observerEndpoint == epoch.endpoint,
              snapshot.isEnabled
        else { return nil }

        let observationDeliverable = epoch.allowsSupplement
            && snapshot.isDeliverable
            && !inventory.isEmpty
            && snapshot.linkSetRevision == inventory.linkSetRevision
        let communicationDeliverable = epoch.allowsCommunicationSupplement
            && snapshot.isCommunicationDeliverable
            && inventory.hasConnections
            && snapshot.communicationRevision == inventory.communicationRevision

        guard observationDeliverable || communicationDeliverable else { return nil }

        let excluded = inventory.excludedRestoredReferences
        let entries = observationDeliverable
            ? snapshot.entries.filter { !excluded.contains($0.reference) }
            : []
        let attentionRequests = observationDeliverable
            ? snapshot.attentionRequests.filter { !excluded.contains($0.reference) }
            : []
        let unacknowledgedOverflowCount = observationDeliverable ? snapshot.unacknowledgedOverflowCount : 0
        let filteredMessages: [AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage] = if allowsOverseerMessages {
            snapshot.overseerMessages.filter { message in
                guard !excluded.contains(message.reference) else { return false }
                if let allowedSource = allowedOverseerMessageSourceSessionID,
                   message.sourceSessionID != allowedSource
                {
                    return false
                }
                switch message.kind {
                case .overseer:
                    return observationDeliverable
                case .peer:
                    return allowsPeerMessages && communicationDeliverable
                }
            }
        } else {
            []
        }

        let effectiveSnapshot = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: snapshot.observerEndpoint,
            queueEpoch: snapshot.queueEpoch,
            queueRevision: snapshot.queueRevision,
            linkSetRevision: snapshot.linkSetRevision,
            communicationRevision: snapshot.communicationRevision,
            isEnabled: snapshot.isEnabled,
            isDeliverable: observationDeliverable,
            isCommunicationDeliverable: communicationDeliverable,
            entries: entries,
            attentionRequests: attentionRequests,
            overseerMessages: filteredMessages,
            communicationPeers: communicationDeliverable ? snapshot.communicationPeers : [],
            unacknowledgedOverflowCount: unacknowledgedOverflowCount,
            overflowProduced: snapshot.overflowProduced,
            autoWakeLanes: observationDeliverable
                ? snapshot.autoWakeLanes.filter { !excluded.contains($0.reference) }
                : []
        )
        guard effectiveSnapshot.hasDeliverableContent else { return nil }

        if observationDeliverable {
            func permitsMetadata(_ metadata: AgentSessionLinkPassiveStatusNotices.ManagedMetadata?, reference: DomainAgentSessionLinkReference, sessionID: UUID) -> Bool {
                metadata == nil || inventory.items.contains {
                    $0.reference == reference && $0.targetSessionID == sessionID && $0.capabilityNames.contains("manage")
                }
            }
            guard effectiveSnapshot.entries.allSatisfy({ permitsMetadata($0.managedMetadata, reference: $0.reference, sessionID: $0.targetSessionID) }),
                  effectiveSnapshot.attentionRequests.allSatisfy({ permitsMetadata($0.managedMetadata, reference: $0.reference, sessionID: $0.targetSessionID) }) else { return nil }
            let granted = Set(inventory.items.map(\.targetSessionID))
            guard effectiveSnapshot.entries.allSatisfy({ granted.contains($0.targetSessionID) }) else { return nil }
            guard effectiveSnapshot.attentionRequests.allSatisfy({ request in
                request.occurrence.queueEpoch == effectiveSnapshot.queueEpoch
                    && inventory.items.contains(where: {
                        $0.targetSessionID == request.targetSessionID
                            && $0.reference == request.reference
                    })
            }) else { return nil }
        }

        let snapshotPeersByEndpoint = Dictionary(
            uniqueKeysWithValues: effectiveSnapshot.communicationPeers.map { ($0.endpoint, $0) }
        )
        let inventoryPeersByEndpoint = Dictionary(
            uniqueKeysWithValues: inventory.communicationPeers.map { ($0.endpoint, $0) }
        )
        guard effectiveSnapshot.overseerMessages.allSatisfy({ message in
            guard message.occurrence.queueEpoch == effectiveSnapshot.queueEpoch,
                  message.observerEndpoint == epoch.endpoint else { return false }
            switch message.kind {
            case .overseer:
                return inventory.items.contains(where: {
                    $0.targetSessionID == message.sourceSessionID
                        && $0.reference == message.reference
                })
            case .peer:
                // Reducer peer evidence is authoritative for every accepted sender; never treat
                // absence from a partial tracked inventory cache as denial.
                guard let snapPeer = snapshotPeersByEndpoint[message.sourceEndpoint],
                      snapPeer.references.contains(message.reference),
                      message.membershipGeneration == nil || snapPeer.membershipGeneration == message.membershipGeneration
                else { return false }
                if let invPeer = inventoryPeersByEndpoint[message.sourceEndpoint] {
                    guard invPeer.references.contains(message.reference),
                          message.membershipGeneration == nil || invPeer.membershipGeneration == message.membershipGeneration
                    else { return false }
                }
                return true
            }
        }) else { return nil }
        return effectiveSnapshot
    }

    /// Releases the claim parked against a definitively terminal logical dispatch.
    ///
    /// Use this when a dispatch will never be retried under the same ID (a cancelled turn, a dropped
    /// queue entry, a run that failed terminally). Not acknowledging it: the supplement stays owed to
    /// the next dispatch, which is exactly the pre-acceptance failure contract.
    ///
    /// Epoch-token-gated for the same reason `accept` is. A dispatch ID is only unique within an
    /// epoch, so a late abandonment from a superseded incarnation would otherwise delete the *current*
    /// incarnation's pending claim under the same ID — silently re-rendering a fragment that was
    /// already reserved, or dropping one that a retry was about to reuse.
    package func abandon(_ claim: AgentSessionLinkOutboundPromptClaim) {
        guard var state = states[claim.observerSessionID] else { return }
        guard state.pending[claim.dispatchID] == claim else { return }
        state.removePending(claim.dispatchID)
        states[claim.observerSessionID] = state
    }

    /// Acknowledges one accepted dispatch.
    ///
    /// Consumption is exactly-once and revision-monotonic: a late acceptance carrying an older
    /// revision (an in-flight retry that lands after a membership change already shipped) clears its
    /// own claim without regressing the acknowledged revision, so the newer supplement stays owed.
    ///
    /// Two things make it incarnation-safe. It never *creates* state, so an acceptance arriving after
    /// the observer's binding disappeared cannot repopulate an acknowledgement that would silence the
    /// next incarnation reusing that UUID. And it refuses any claim minted in a superseded epoch, so
    /// a retry rendered before an incarnation or eligibility transition can neither be consumed nor
    /// resurrect the state it was rendered against.
    ///
    /// Acceptance also retires every other pending claim at or below the acknowledged revision. That
    /// is what bounds the table: a dispatch that failed, was superseded, or was requeued under a
    /// different logical ID leaves a claim behind, and nothing else would ever collect it.
    package func accept(_ claim: AgentSessionLinkOutboundPromptClaim) {
        guard var state = states[claim.observerSessionID] else { return }
        guard state.epochToken == claim.epochToken else { return }
        if state.pending[claim.dispatchID] == claim {
            state.removePending(claim.dispatchID)
        }
        // The guidance the model was physically handed. Monotone, and advanced only for a batch that
        // actually reached the provider, so a failed or budget-omitted render leaves the full block
        // owed. Two claims rendered before the first acceptance may both carry it — harmless
        // duplication, deliberately preferred over a lease.
        if let passive = claim.passive, passive.renderedStatusEnvelope {
            let laneRevision = passive.guidanceRevision
            state.lastAcceptedLaneGuidanceRevision = max(
                state.lastAcceptedLaneGuidanceRevision ?? laneRevision,
                laneRevision
            )
        }
        if let inventoryRevision = claim.inventoryGuidanceRevision {
            state.lastAcceptedInventoryGuidanceRevision = max(
                state.lastAcceptedInventoryGuidanceRevision ?? inventoryRevision,
                inventoryRevision
            )
        }
        // A passive-only claim settles nothing further here. Its receipt belongs to the bridge-owned
        // queue, which fences it on its own epoch and revision, so this store neither applies nor
        // blocks it.
        // That separation is what keeps a stale passive receipt from suppressing a valid membership
        // acknowledgement and vice versa.
        guard let membership = claim.membership else {
            states[claim.observerSessionID] = state
            return
        }
        // Resolving the ambiguity `claim(_:)` recorded cannot wait for the forward-acknowledgement
        // gate below. A closing notice acknowledged at an already-acknowledged empty state is not a
        // forward move — its `(revision, hadLinks)` pair is unchanged — yet that is exactly the
        // notice owed for an inventory that was restored and possibly delivered at the same
        // revision. Leaving the mark set there would re-emit that notice on every later dispatch
        // instead of settling after one.
        //
        // A confirmed closing notice only covers exposure at or below its own revision, so a newer
        // unacknowledged inventory keeps its mark and still earns its own notice.
        if !membership.hasLinks,
           let exposedRevision = state.possiblyDeliveredLinkRevision,
           membership.revision.isNotRegressing(comparedTo: exposedRevision)
        {
            state.possiblyDeliveredLinkRevision = nil
        }
        guard AgentSessionLinkPromptSupplementDecision.isForwardMembershipAcknowledgement(
            lastAcceptedRevision: state.lastAcceptedRevision,
            lastAcceptedHadLinks: state.lastAcceptedHadLinks,
            lastAcceptedHadOutboundLinks: state.lastAcceptedHadOutboundLinks,
            lastAcceptedHadConnections: state.lastAcceptedHadConnections,
            claimRevision: membership.revision,
            claimHasLinks: membership.hasLinks,
            claimHasOutboundLinks: membership.hasOutboundLinks,
            claimHasConnections: membership.hasConnections,
            lastAcceptedExcludedRestoredReferences: state.lastAcceptedExcludedRestoredReferences,
            claimExcludedRestoredReferences: membership.excludedRestoredReferences
        ) else {
            states[claim.observerSessionID] = state
            return
        }
        state.lastAcceptedRevision = membership.revision
        state.lastAcceptedHadLinks = membership.hasLinks
        state.lastAcceptedHadOutboundLinks = membership.hasOutboundLinks
        state.lastAcceptedHadConnections = membership.hasConnections
        state.lastAcceptedExcludedRestoredReferences = membership.excludedRestoredReferences
        state.recordPossibleDelivery(of: claim)
        // A replacement on the same dispatch may carry different passive notices.
        for dispatchID in state.pendingOrder
            where dispatchID != claim.dispatchID && (state.pending[dispatchID]?.membership?.revision)
            .map({ membership.revision.isNotRegressing(comparedTo: $0) }) == true
        {
            state.removePending(dispatchID)
        }
        states[claim.observerSessionID] = state
    }

    package func invalidateAcknowledgedContext(observerSessionID: UUID) {
        guard var state = states[observerSessionID] else { return }
        guard state.lastAcceptedRevision != nil
            || state.possiblyDeliveredLinkRevision != nil
            || state.lastAcceptedInventoryGuidanceRevision != nil
            || state.lastAcceptedLaneGuidanceRevision != nil
        else {
            return
        }
        state.lastAcceptedRevision = nil
        state.lastAcceptedHadLinks = false
        state.lastAcceptedHadOutboundLinks = false
        state.lastAcceptedHadConnections = false
        state.lastAcceptedExcludedRestoredReferences = []
        state.lastAcceptedInventoryGuidanceRevision = nil
        state.possiblyDeliveredLinkRevision = nil
        state.lastAcceptedLaneGuidanceRevision = nil
        states[observerSessionID] = state
    }

    /// Forgets an endpoint entirely. Called when a session's live binding disappears: a new
    /// incarnation of the same UUID must start from "never acknowledged".
    ///
    /// Dropping the whole state is safe precisely because the epoch token is never reused: claims
    /// still in flight for the forgotten incarnation can never match the state a later incarnation
    /// of the same session UUID creates.
    package func forget(observerSessionID: UUID) {
        states.removeValue(forKey: observerSessionID)
    }

    package func retainOnly(observerSessionIDs: Set<UUID>) {
        for sessionID in states.keys where !observerSessionIDs.contains(sessionID) {
            states.removeValue(forKey: sessionID)
        }
    }

    /// The immutable claim currently reserved for one exact logical dispatch, if it is still live.
    ///
    /// Read-only and side-effect free. Auto-wake's shared physical-acquisition fence uses this to
    /// bind its attempted attention component to what was actually rendered, rather than to mutable
    /// queue state absorbed after composition.
    package func pendingClaim(
        dispatchID: AgentSessionLinkPromptDispatchID,
        observerSessionID: UUID
    ) -> AgentSessionLinkOutboundPromptClaim? {
        states[observerSessionID]?.pending[dispatchID]
    }

    // MARK: Test support

    package func test_pendingClaim(
        dispatchID: AgentSessionLinkPromptDispatchID,
        observerSessionID: UUID
    ) -> AgentSessionLinkOutboundPromptClaim? {
        pendingClaim(dispatchID: dispatchID, observerSessionID: observerSessionID)
    }

    package func test_lastAcceptedLaneGuidanceRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.lastAcceptedLaneGuidanceRevision
    }

    package func test_lastAcceptedRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.lastAcceptedRevision?.outbound
    }

    package func test_lastAcceptedCommunicationRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.lastAcceptedRevision?.communication
    }

    package func test_lastAcceptedInventoryGuidanceRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.lastAcceptedInventoryGuidanceRevision
    }

    package func test_lastAcceptedHadLinks(observerSessionID: UUID) -> Bool? {
        states[observerSessionID]?.lastAcceptedHadLinks
    }

    package func test_possiblyDeliveredLinkRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.possiblyDeliveredLinkRevision?.outbound
    }

    package func test_possiblyDeliveredCommunicationRevision(observerSessionID: UUID) -> UInt64? {
        states[observerSessionID]?.possiblyDeliveredLinkRevision?.communication
    }

    package func test_pendingClaimCount(observerSessionID: UUID) -> Int {
        states[observerSessionID]?.pending.count ?? 0
    }

    package func test_epochToken(observerSessionID: UUID) -> AgentSessionLinkPromptEpochToken? {
        states[observerSessionID]?.epochToken
    }

    package func test_hasState(observerSessionID: UUID) -> Bool {
        states[observerSessionID] != nil
    }
}

// MARK: - Supplement eligibility

/// Whether one observing session may be told about its links at all.
///
/// Mirrors Oversee's Add eligibility so a session that could never perform outbound observer
/// operations is never handed an outbound inventory supplement. Catalog visibility is independently
/// retained by an inbound link. Pure and value-based so the whole matrix is testable without a view
/// model.
package enum AgentSessionLinkPromptEligibility {
    package struct Input: Equatable {
        package var isChildSession: Bool
        package var isMCPControlled: Bool
        package var isMCPOriginated: Bool
        package var roleAllowsOutboundMonitoring: Bool
        package var roleAllowsCommunication: Bool

        package init(
            isChildSession: Bool,
            isMCPControlled: Bool,
            isMCPOriginated: Bool,
            roleAllowsOutboundMonitoring: Bool,
            roleAllowsCommunication: Bool? = nil
        ) {
            self.isChildSession = isChildSession
            self.isMCPControlled = isMCPControlled
            self.isMCPOriginated = isMCPOriginated
            self.roleAllowsOutboundMonitoring = roleAllowsOutboundMonitoring
            self.roleAllowsCommunication = roleAllowsCommunication ?? roleAllowsOutboundMonitoring
        }
    }

    package static func allowsSupplement(_ input: Input) -> Bool {
        !input.isChildSession
            && !input.isMCPControlled
            && !input.isMCPOriginated
            && input.roleAllowsOutboundMonitoring
    }

    package static func allowsCommunicationSupplement(_ input: Input) -> Bool {
        !input.isChildSession
            && !input.isMCPControlled
            && !input.isMCPOriginated
            && input.roleAllowsCommunication
    }

    package static func effectiveInventory(
        _ inventory: AgentSessionLinkPromptInventory,
        input: Input
    ) -> AgentSessionLinkPromptInventory {
        let allowsOutbound = allowsSupplement(input)
        let allowsCommunication = allowsCommunicationSupplement(input)
        if allowsOutbound, allowsCommunication { return inventory }
        return AgentSessionLinkPromptInventory(
            observerSessionID: inventory.observerSessionID,
            linkSetRevision: inventory.linkSetRevision,
            items: allowsOutbound ? inventory.items : [],
            communicationRevision: inventory.communicationRevision,
            eligiblePeerCount: allowsCommunication ? inventory.eligiblePeerCount : 0,
            connections: allowsCommunication ? inventory.connections : [],
            communicationPeers: allowsCommunication ? inventory.communicationPeers : [],
            isCommunicationSuspended: inventory.isCommunicationSuspended || (!allowsCommunication && inventory.hasConnections),
            excludedRestoredReferences: allowsCommunication ? inventory.excludedRestoredReferences : []
        )
    }
}

// MARK: - Composition

/// Appends the supplement as a distinct, final RepoPrompt envelope.
///
/// It is applied **after** user-controlled attachments, workflow, skill, and file-map composition and
/// never mutates an `AgentChatItem`, the local user-authored text, or persisted pending-instruction
/// text. The provider sees it; the transcript never does.
package enum AgentSessionLinkPromptComposer {
    package static func decorated(_ providerText: String, with claim: AgentSessionLinkOutboundPromptClaim?) -> String {
        guard let claim else { return providerText }
        return decorated(providerText, fragment: claim.fragment)
    }

    /// Headless and ACP variant.
    ///
    /// `systemPrompt` is deliberately untouched: resumed ACP and headless providers omit it entirely,
    /// so the base instructions are not a valid channel for a changing inventory.
    package static func decorated(
        _ message: AgentMessage,
        with claim: AgentSessionLinkOutboundPromptClaim?
    ) -> AgentMessage {
        guard let claim else { return message }
        var decorated = message
        decorated.userMessage = self.decorated(message.userMessage, with: claim)
        return decorated
    }

    package static func decorated(_ providerText: String, fragment: String) -> String {
        let trimmedFragment = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFragment.isEmpty else { return providerText }
        guard !providerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return trimmedFragment
        }
        return "\(providerText)\n\n\(trimmedFragment)"
    }
}
