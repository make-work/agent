import Foundation

/// Single owner of user-visible copy and confirmation-policy rules for directional session links,
/// the Link & Edit editor, and one-row-per-counterpart relationship summaries.
package enum AgentSessionLinkPairEditorCopy {
    // MARK: - Entry points & actions

    package static let linkSessionsMenuTitle = "Link sessions…"
    package static let linkSessionsButtonTitle = "Link sessions…"
    package static let editLinkActionTitle = "Edit"
    package static let editPermissionsMenuTitle = "Edit permissions…"
    package static let unlinkSessionsActionTitle = "Unlink sessions"
    package static let openSessionActionTitle = "Open"
    package static let linkConfirmButtonTitle = "Link"
    package static let saveConfirmButtonTitle = "Save"
    package static let cancelButtonTitle = "Cancel"
    package static let linkedSessionsSectionHeader = "Linked sessions"
    package static let noEligibleLinkPeers = "No eligible sessions to link"

    // MARK: - Session-ID sheet for Link sessions…

    package static func linkPairSessionIDSheetTitle(session: String) -> String {
        "Choose a session to link with \"\(session)\""
    }

    package static let linkPairSessionIDFieldAccessibilityLabel = "Session ID to link with"
    package static let linkPairSessionIDSubmitButton = "Continue…"

    // MARK: - Editor notice & row labels

    package static let editorTitleNew = "Link sessions"
    package static let editorTitleEdit = "Edit session link"

    /// Exact required wake-cost notice displayed in the Link & Edit editor.
    package static let wakeCostNotice =
        "Both sessions can message each other. Messages can start a turn even when routine status Auto-wake is off. Pausing all automatic wakes stops these starts."

    package static func directionRowLabel(holder: String, subject: String) -> String {
        "What \(holder) can do in \(subject)"
    }

    package static func levelTitle(_ level: DomainAgentSessionLinkLevel) -> String {
        switch level {
        case .messages: "Messages"
        case .observe: "Observe"
        case .manage: "Manage"
        }
    }

    package static func levelExplanation(_ level: DomainAgentSessionLinkLevel) -> String {
        switch level {
        case .messages:
            "Send and receive messages only."
        case .observe:
            "Read the chat and receive updates."
        case .manage:
            "Read the chat, receive updates, assign work, and control eligible actions."
        }
    }

    package static let observeAndManageLegend =
        "Observe lets a session read the chat and receive updates. Manage also lets it assign work and control eligible actions."

    package static func directionVerb(_ level: DomainAgentSessionLinkLevel) -> String {
        switch level {
        case .messages: "Messages"
        case .observe: "Observes"
        case .manage: "Manages"
        }
    }

    /// Compact relationship summary for one counterpart row, naming both directions for asymmetric pairs.
    package static func compactDirectionSummary(
        selfName: String,
        peerName: String,
        yourLevel: DomainAgentSessionLinkLevel?,
        peerLevel: DomainAgentSessionLinkLevel?
    ) -> String {
        guard let yourLevel, let peerLevel else {
            return restrictedRelationshipSummary(
                selfName: selfName,
                peerName: peerName,
                yourLevel: yourLevel,
                peerLevel: peerLevel
            )
        }
        switch (yourLevel, peerLevel) {
        case (.messages, .messages):
            return "Messages"
        case (.observe, .observe):
            return "Observes both ways"
        case (.manage, .manage):
            return "Manages both ways"
        case (.observe, .messages):
            return "Observes \(peerName) · \(peerName) messages \(selfName)"
        case (.manage, .messages):
            return "Manages \(peerName) · \(peerName) messages \(selfName)"
        case (.messages, .observe):
            return "\(peerName) observes \(selfName) · \(selfName) messages \(peerName)"
        case (.messages, .manage):
            return "\(peerName) manages \(selfName) · \(selfName) messages \(peerName)"
        case (.observe, .manage):
            return "\(selfName) observes \(peerName) · \(peerName) manages \(selfName)"
        case (.manage, .observe):
            return "\(selfName) manages \(peerName) · \(peerName) observes \(selfName)"
        }
    }

    /// Full directional sentence for accessibility, tooltips, and menus, always naming both sessions.
    package static func fullDirectionSummary(
        selfName: String,
        peerName: String,
        yourLevel: DomainAgentSessionLinkLevel?,
        peerLevel: DomainAgentSessionLinkLevel?
    ) -> String {
        guard let yourLevel, let peerLevel else {
            return restrictedRelationshipSummary(
                selfName: selfName,
                peerName: peerName,
                yourLevel: yourLevel,
                peerLevel: peerLevel
            )
        }
        switch (yourLevel, peerLevel) {
        case (.messages, .messages):
            return "Messages: \(selfName) and \(peerName) can message each other."
        case (.observe, .observe):
            return "Observes both ways: \(selfName) observes \(peerName) and \(peerName) observes \(selfName)."
        case (.manage, .manage):
            return "Manages both ways: \(selfName) manages \(peerName) and \(peerName) manages \(selfName)."
        default:
            let yourVerb = directionVerb(yourLevel).lowercased()
            let peerVerb = directionVerb(peerLevel).lowercased()
            return "\(selfName) \(yourVerb) \(peerName); \(peerName) \(peerVerb) \(selfName)."
        }
    }

    private static func restrictedRelationshipSummary(
        selfName: String,
        peerName: String,
        yourLevel: DomainAgentSessionLinkLevel?,
        peerLevel: DomainAgentSessionLinkLevel?
    ) -> String {
        let yours = yourLevel.map { directionVerb($0).lowercased() } ?? "holds restricted access to"
        let peers = peerLevel.map { directionVerb($0).lowercased() } ?? "holds restricted access to"
        return "\(selfName) \(yours) \(peerName); \(peerName) \(peers) \(selfName) (restricted legacy link)."
    }

    // MARK: - Warnings & locks

    package static let scopeLockedBadge = "Scope-owned (locked)"
    package static let scopeLockedExplanation =
        "This direction is owned by an active delegation scope. Manage or revoke it under Active delegations."
    package static let dormantScopedLinkWarning =
        "A saved scope-owned link for this pair is not currently active. Manage or revoke its delegation scope, or unlink this pair before changing permissions."
    package static let unavailablePeerWarning = "This session is currently unavailable."
    package static let unsavedLinkWarning = "Link changes are active locally but not saved on disk yet."
    package static let restrictedLinkWarning =
        "This pair includes a restricted legacy grant. Unlink it before setting standard permissions."
    package static let staleEditMessage =
        "Permissions or session state changed while you were editing. Review the refreshed choices before saving."
    package static let possibleTurnCostNote =
        "Messages and automatic wakes can start model turns on idle sessions and may incur provider charges."
}

/// Strictly scopes legacy `suppressOversightLinkConfirmation` to established Oversee shortcuts.
/// It can never skip the Link/Edit editor or authorize a later escalation of an existing pair.
package enum AgentSessionLinkPairConfirmationPolicy {
    package enum EntryPoint: Equatable, Sendable {
        case legacyOverseeShortcut
        case linkOrEditEditor
        case escalation
    }

    package static func allowsLegacySuppression(for entryPoint: EntryPoint) -> Bool {
        switch entryPoint {
        case .legacyOverseeShortcut: true
        case .linkOrEditEditor, .escalation: false
        }
    }
}

/// Pure, single-confirmation summary presented by the Link & Edit editor before committing.
package struct AgentSessionLinkPairConfirmationSummary: Equatable, Sendable {
    package let firstName: String
    package let secondName: String
    package let firstShortID: String
    package let secondShortID: String
    package let wasLinked: Bool
    package let beforeFirstToSecond: DomainAgentSessionLinkLevel?
    package let beforeSecondToFirst: DomainAgentSessionLinkLevel?
    package let afterFirstToSecond: DomainAgentSessionLinkLevel
    package let afterSecondToFirst: DomainAgentSessionLinkLevel
    package let firstToSecondScopeID: UUID?
    package let secondToFirstScopeID: UUID?
    package let fullAccessEnabled: Bool
    package let independentScopeSummaries: [String]

    package init(
        firstName: String,
        secondName: String,
        firstShortID: String,
        secondShortID: String,
        wasLinked: Bool,
        beforeFirstToSecond: DomainAgentSessionLinkLevel?,
        beforeSecondToFirst: DomainAgentSessionLinkLevel?,
        afterFirstToSecond: DomainAgentSessionLinkLevel,
        afterSecondToFirst: DomainAgentSessionLinkLevel,
        firstToSecondScopeID: UUID? = nil,
        secondToFirstScopeID: UUID? = nil,
        fullAccessEnabled: Bool = false,
        independentScopeSummaries: [String] = []
    ) {
        self.firstName = firstName
        self.secondName = secondName
        self.firstShortID = firstShortID
        self.secondShortID = secondShortID
        self.wasLinked = wasLinked
        self.beforeFirstToSecond = beforeFirstToSecond
        self.beforeSecondToFirst = beforeSecondToFirst
        self.afterFirstToSecond = afterFirstToSecond
        self.afterSecondToFirst = afterSecondToFirst
        self.firstToSecondScopeID = firstToSecondScopeID
        self.secondToFirstScopeID = secondToFirstScopeID
        self.fullAccessEnabled = fullAccessEnabled
        self.independentScopeSummaries = independentScopeSummaries
    }

    package var hasChanges: Bool {
        !wasLinked
            || beforeFirstToSecond != afterFirstToSecond
            || beforeSecondToFirst != afterSecondToFirst
    }

    package var confirmButtonTitle: String {
        wasLinked
            ? AgentSessionLinkPairEditorCopy.saveConfirmButtonTitle
            : AgentSessionLinkPairEditorCopy.linkConfirmButtonTitle
    }

    package var sessionsLine: String {
        "\(firstName) (\(firstShortID)) ↔ \(secondName) (\(secondShortID))"
    }

    package var beforeAfterLines: [String] {
        let beforeAB = beforeFirstToSecond.map(AgentSessionLinkPairEditorCopy.levelTitle) ?? "Not linked"
        let beforeBA = beforeSecondToFirst.map(AgentSessionLinkPairEditorCopy.levelTitle) ?? "Not linked"
        let afterAB = AgentSessionLinkPairEditorCopy.levelTitle(afterFirstToSecond)
        let afterBA = AgentSessionLinkPairEditorCopy.levelTitle(afterSecondToFirst)
        return [
            "\(AgentSessionLinkPairEditorCopy.directionRowLabel(holder: firstName, subject: secondName)): \(beforeAB) → \(afterAB)",
            "\(AgentSessionLinkPairEditorCopy.directionRowLabel(holder: secondName, subject: firstName)): \(beforeBA) → \(afterBA)"
        ]
    }

    package var fullAccessLine: String {
        if fullAccessEnabled {
            return "Effective Full Access: ON (active observation grants can elevate to full control while Overseer Full Access is enabled; saved levels remain separate)."
        }
        return "Effective Full Access: Off (saved directional levels apply as shown)."
    }

    package var independentScopesLine: String {
        if independentScopeSummaries.isEmpty {
            return "Independent scopes: None active for this pair."
        }
        return "Independent scopes (unchanged by link edits or unlinking): "
            + independentScopeSummaries.joined(separator: "; ")
    }

    package var turnCostLine: String {
        AgentSessionLinkPairEditorCopy.possibleTurnCostNote
    }
}

/// Explicit confirmation payload for whole-pair Unlink across the sidebar, popover, and editor.
package struct AgentSessionLinkPairUnlinkConfirmation: Equatable, Sendable {
    package let firstName: String
    package let secondName: String
    package let supportingRecordDescriptions: [String]
    package let independentScopeSummaries: [String]

    package init(
        firstName: String,
        secondName: String,
        supportingRecordDescriptions: [String],
        independentScopeSummaries: [String] = []
    ) {
        self.firstName = firstName
        self.secondName = secondName
        self.supportingRecordDescriptions = supportingRecordDescriptions
        self.independentScopeSummaries = independentScopeSummaries
    }

    package var title: String {
        "Unlink \(firstName) and \(secondName)?"
    }

    package var confirmButtonTitle: String {
        AgentSessionLinkPairEditorCopy.unlinkSessionsActionTitle
    }

    package var cancelButtonTitle: String {
        AgentSessionLinkPairEditorCopy.cancelButtonTitle
    }

    package var message: String {
        var lines: [String] = []
        if supportingRecordDescriptions.isEmpty {
            lines.append("Removes all saved and live link permissions between \(firstName) and \(secondName).")
        } else {
            lines.append("This removes every supporting link record between \(firstName) and \(secondName):")
            for record in supportingRecordDescriptions {
                lines.append("• \(record)")
            }
        }
        if !independentScopeSummaries.isEmpty {
            lines.append("Independent delegation scopes are not revoked: " + independentScopeSummaries.joined(separator: "; "))
        }
        return lines.joined(separator: "\n")
    }
}
