import Foundation
import RepoPromptDomainRuntime

extension AgentMonitorPillProps {
    /// Derived hold state for one linked pair under an enabled `automaticLinkTurnLimit`.
    struct TurnBudgetHold: Equatable {
        let pair: DomainAgentSessionLinkPairKey
        let used: Int
        let limit: Int
        let revision: Int64

        var statusBadgeText: String {
            "On hold"
        }

        var detailLabel: String {
            "\(used) of \(limit) automatic \(limit == 1 ? "turn" : "turns") used"
        }
    }

    /// One explicit Messages-only grant touching this endpoint.
    /// Carries no status, unread activity, Auto-wake, or snooze state.
    struct MessagesPeer: Equatable, Identifiable {
        let linkID: UUID
        let generation: UInt64
        let peerSessionID: UUID
        let peerEndpoint: DomainAgentSessionLinkEndpointIdentity
        let linkCreatedAt: Date?
        let displayName: String
        let providerDisplayName: String?
        let locationLabel: String?
        let isPeerAvailable: Bool

        init(
            linkID: UUID,
            generation: UInt64,
            peerSessionID: UUID,
            peerEndpoint: DomainAgentSessionLinkEndpointIdentity,
            linkCreatedAt: Date? = nil,
            displayName: String,
            providerDisplayName: String?,
            locationLabel: String? = nil,
            isPeerAvailable: Bool = true
        ) {
            self.linkID = linkID
            self.generation = generation
            self.peerSessionID = peerSessionID
            self.peerEndpoint = peerEndpoint
            self.linkCreatedAt = linkCreatedAt
            self.displayName = displayName
            self.providerDisplayName = providerDisplayName
            self.locationLabel = locationLabel
            self.isPeerAvailable = isPeerAvailable
        }

        var id: UUID {
            linkID
        }

        var rowKey: String {
            "\(linkID.uuidString)-\(generation)"
        }

        var peerRoute: AgentSessionDeepLinkRoute {
            AgentSessionDeepLinkRoute(
                windowID: peerEndpoint.windowID,
                workspaceID: peerEndpoint.workspaceID,
                tabID: peerEndpoint.tabID,
                sessionID: peerEndpoint.sessionID
            )
        }
    }

    /// One derived inspector row per counterpart session, merging outbound, inbound, and
    /// explicit Messages grants from the same authority projection.
    struct Counterpart: Equatable, Identifiable {
        let peerSessionID: UUID
        let peerEndpoint: DomainAgentSessionLinkEndpointIdentity
        let displayName: String
        let providerDisplayName: String?
        let locationLabel: String?
        let yourLevel: DomainAgentSessionLinkLevel?
        let peerLevel: DomainAgentSessionLinkLevel?
        let yourSourceScopeID: UUID?
        let peerSourceScopeID: UUID?
        let outbound: Outbound?
        let inbound: Inbound?
        let messagesPeer: MessagesPeer?
        let isUnavailable: Bool
        let turnBudgetHold: TurnBudgetHold?

        var id: UUID {
            peerSessionID
        }

        /// Status, New, lane Auto-wake, and Snooze controls appear ONLY where the current side observes.
        var showsObservationControls: Bool {
            outbound != nil
        }

        var isRestricted: Bool {
            yourLevel == nil || peerLevel == nil
        }

        var isScopeLocked: Bool {
            yourSourceScopeID != nil || peerSourceScopeID != nil
        }

        var peerRoute: AgentSessionDeepLinkRoute? {
            outbound?.targetRoute ?? inbound?.observerRoute ?? messagesPeer?.peerRoute
        }

        var rowKey: String {
            [outbound?.rowKey, inbound?.rowKey, messagesPeer?.rowKey]
                .compactMap(\.self)
                .joined(separator: "|")
        }

        var shortID: String {
            AgentMonitorSessionIDFormatter.short(peerSessionID)
        }

        var fullID: String {
            peerSessionID.uuidString
        }

        func compactDirectionSummary(selfName: String) -> String {
            AgentSessionLinkPairEditorCopy.compactDirectionSummary(
                selfName: selfName,
                peerName: displayName,
                yourLevel: yourLevel,
                peerLevel: peerLevel
            )
        }

        func fullDirectionSummary(selfName: String) -> String {
            AgentSessionLinkPairEditorCopy.fullDirectionSummary(
                selfName: selfName,
                peerName: displayName,
                yourLevel: yourLevel,
                peerLevel: peerLevel
            )
        }

        func accessibilityDescription(selfName: String) -> String {
            var parts = [fullDirectionSummary(selfName: selfName), "session \(fullID)"]
            if let outbound {
                parts.append(outbound.status.accessibilityLabel)
                parts.append(outbound.activityAccessibilityLabel)
                if outbound.hasUnreadActivity {
                    parts.append("New activity")
                }
            }
            if isScopeLocked {
                parts.append(AgentSessionLinkPairEditorCopy.scopeLockedBadge)
            }
            if isUnavailable {
                parts.append(AgentSessionLinkPairEditorCopy.unavailablePeerWarning)
            }
            if let hold = turnBudgetHold {
                parts.append("\(hold.statusBadgeText), \(hold.detailLabel)")
            }
            return parts.joined(separator: ", ")
        }

        var resumeActionLabel: String {
            "Resume automatic turns with \(displayName)"
        }

        var openActionLabel: String {
            "Open \(displayName)"
        }

        var editActionLabel: String {
            "Edit permissions with \(displayName)"
        }

        var unlinkActionLabel: String {
            "Unlink sessions with \(displayName)"
        }

        /// Exact live references displayed for this counterpart, used to fence Unlink against drift.
        var allLiveReferences: Set<DomainAgentSessionLinkReference> {
            var refs: Set<DomainAgentSessionLinkReference> = []
            if let outbound {
                refs.insert(DomainAgentSessionLinkReference(linkID: outbound.linkID, generation: outbound.generation))
            }
            if let inbound {
                refs.insert(DomainAgentSessionLinkReference(linkID: inbound.linkID, generation: inbound.generation))
            }
            if let messagesPeer {
                refs.insert(DomainAgentSessionLinkReference(linkID: messagesPeer.linkID, generation: messagesPeer.generation))
            }
            return refs
        }

        /// Only a single, unilateral, user-owned (unscoped) legacy Manage link may use the bounded
        /// Undo banner that recreates an unscoped Manage link. Scoped links and multi-record/Messages/
        /// Observe pairs must never enter the unscoped Undo path.
        var allowsLegacyUnscopedUndoOnUnlink: Bool {
            guard !isScopeLocked, messagesPeer == nil else { return false }
            let singleManagedOutbound = outbound != nil && outbound?.level == .manage && inbound == nil
            let singleManagedInbound = inbound != nil && inbound?.level == .manage && outbound == nil
            return singleManagedOutbound || singleManagedInbound
        }
    }

    /// Only already-managed outbound targets block the legacy Oversee preview; Observe-only
    /// targets stay previewable so submitting hands off to the Link & Edit editor.
    var existingManagedOutboundTargetIDs: Set<UUID> {
        Set(outbound.filter { $0.level == .manage }.map(\.targetSessionID))
    }

    var resolvedSelfDisplayName: String {
        if let name = selfDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return sessionID.map(AgentMonitorSessionIDFormatter.short) ?? "This session"
    }

    /// True when this session has any active relationship (outbound, inbound, or Messages-only).
    var hasLinkedCounterparts: Bool {
        !outbound.isEmpty || !inbound.isEmpty || !messagesPeers.isEmpty
    }

    var heldCounterpartCount: Int {
        counterparts.count(where: { $0.turnBudgetHold != nil })
    }

    var hasHeldCounterparts: Bool {
        !turnBudgetHoldsByPeerSessionID.isEmpty
    }

    /// True when the current persistence layer indicates unsaved/pending/failed continuity state.
    var hasUnsavedPersistenceWarning: Bool {
        switch persistence.availability {
        case .saving, .blocked:
            true
        case .loading, .ready, .dormant, .suppressed:
            false
        }
    }

    /// Derives exactly one row per counterpart from `outbound`, `inbound`, and `messagesPeers`.
    /// Observed rows keep dashboard active-first sort order; non-observed rows follow alphabetically.
    var counterparts: [Counterpart] {
        var outboundByPeer: [UUID: Outbound] = [:]
        for row in outbound {
            outboundByPeer[row.targetSessionID] = row
        }
        var inboundByPeer: [UUID: Inbound] = [:]
        for row in inbound {
            inboundByPeer[row.observerSessionID] = row
        }
        var messagesByPeer: [UUID: MessagesPeer] = [:]
        for row in messagesPeers {
            messagesByPeer[row.peerSessionID] = row
        }

        let sortedOutboundIDs = AgentMonitorDashboardSortPolicy.sorted(outbound).map(\.targetSessionID)
        var orderedPeerIDs: [UUID] = []
        var seen: Set<UUID> = []
        for id in sortedOutboundIDs where seen.insert(id).inserted {
            orderedPeerIDs.append(id)
        }
        let nonObservedIDs = Set(inboundByPeer.keys).union(messagesByPeer.keys).subtracting(seen)
        let sortedNonObserved = nonObservedIDs.sorted { lhs, rhs in
            let lhsName = inboundByPeer[lhs]?.displayName ?? messagesByPeer[lhs]?.displayName ?? lhs.uuidString
            let rhsName = inboundByPeer[rhs]?.displayName ?? messagesByPeer[rhs]?.displayName ?? rhs.uuidString
            let order = lhsName.localizedStandardCompare(rhsName)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.uuidString < rhs.uuidString
        }
        orderedPeerIDs.append(contentsOf: sortedNonObserved)

        return orderedPeerIDs.compactMap { peerID in
            let out = outboundByPeer[peerID]
            let inb = inboundByPeer[peerID]
            let msg = messagesByPeer[peerID]
            guard let peerEndpoint = out?.targetEndpoint ?? inb?.observerEndpoint ?? msg?.peerEndpoint else {
                return nil
            }
            let displayName = out?.displayName ?? inb?.displayName ?? msg?.displayName
                ?? AgentMonitorSessionIDFormatter.short(peerID)
            let providerDisplayName = out?.providerDisplayName ?? inb?.providerDisplayName ?? msg?.providerDisplayName
            let locationLabel = out?.locationLabel ?? msg?.locationLabel
            let yourLevel: DomainAgentSessionLinkLevel? = out != nil ? out?.level : .messages
            let peerLevel: DomainAgentSessionLinkLevel? = inb != nil ? inb?.level : .messages
            let isUnavailable: Bool = if let out {
                out.status == .unavailable
            } else if let msg {
                !msg.isPeerAvailable
            } else if let inb {
                !inb.isPeerAvailable
            } else {
                false
            }
            return Counterpart(
                peerSessionID: peerID,
                peerEndpoint: peerEndpoint,
                displayName: displayName,
                providerDisplayName: providerDisplayName,
                locationLabel: locationLabel,
                yourLevel: yourLevel,
                peerLevel: peerLevel,
                yourSourceScopeID: out?.sourceScopeID,
                peerSourceScopeID: inb?.sourceScopeID,
                outbound: out,
                inbound: inb,
                messagesPeer: msg,
                isUnavailable: isUnavailable,
                turnBudgetHold: turnBudgetHoldsByPeerSessionID[peerID]
            )
        }
    }
}
