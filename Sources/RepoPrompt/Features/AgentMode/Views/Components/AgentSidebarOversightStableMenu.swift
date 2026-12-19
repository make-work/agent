import Foundation
import RepoPromptDesignSystem
import RepoPromptDomainRuntime

extension AgentSessionRow {
    /// Action wiring for one native (`StableMenuButton`) oversight menu presentation. The
    /// closures forward to the row's own handlers, which re-resolve current props and
    /// revalidate exact endpoints at click time — a frozen item tree is safe because every
    /// mutation is authority-checked when it fires, not when the menu opened.
    struct AgentSidebarOversightMenuActions {
        var openLinkedSession: (DomainAgentSessionLinkEndpointIdentity) -> Void = { _ in }
        var openCreator: (() -> Void)?
        var addInbound: (AgentSidebarOversightMenuProps.ObserverOption) -> Void = { _ in }
        var addOutbound: (AgentSidebarOversightMenuProps.TargetOption) -> Void = { _ in }
        var unlink: (
            _ observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
            _ targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
            _ reference: DomainAgentSessionLinkReference
        ) -> Void = { _, _, _ in }
        var presentChooseTargetSheet: () -> Void = {}
        var presentChooseOverseerSheet: () -> Void = {}
        var linkWithPeer: (AgentSidebarOversightMenuProps.PeerOption) -> Void = { _ in }
        var presentLinkPairSessionIDSheet: () -> Void = {}
        var editLinkedPair: (AgentSidebarOversightMenuProps.Counterpart) -> Void = { _ in }
        var unlinkLinkedPair: (AgentSidebarOversightMenuProps.Counterpart) -> Void = { _ in }
    }

    /// The immutable item tree the native (`StableMenuButton`) oversight presentations —
    /// mark click and hover affordance — build once per activation. The retained NSMenu then
    /// owns it for the presentation's lifetime, so sidebar invalidations cannot repopulate
    /// the open menu the way a re-rendered SwiftUI `Menu`'s content can (and did: cross-window
    /// projection publishes collapsed the menu mid-browse).
    static func sidebarOversightMenuItems(
        _ menu: AgentSidebarOversightMenuProps,
        busyKeys: Set<AgentSidebarOversightActionKey>,
        actions: AgentSidebarOversightMenuActions
    ) -> [StableMenuItem] {
        let hasLinkedCounterparts = !menu.linkedCounterparts.isEmpty
        let hasDirectionalUnlink = !menu.linkedTargets.isEmpty || !menu.linkedObservers.isEmpty
        let hasTopSections = hasLinkedCounterparts || menu.showsCreatedBySection

        func counterpartSubmenu(_ counterpart: AgentSidebarOversightMenuProps.Counterpart) -> StableMenuItem {
            let summary = counterpart.compactSummary(selfName: menu.targetDisplayName)
            let fullSummary = counterpart.fullSummary(selfName: menu.targetDisplayName)
            let busyUnlink = busyKeys.contains(.unlinkPair(
                firstEndpoint: menu.targetEndpoint,
                secondEndpoint: counterpart.peerEndpoint
            ))
            var subItems: [StableMenuItem] = [.header(fullSummary)]
            if !counterpart.peerCurrentlyEligible {
                subItems.append(.message(AgentSessionLinkPairEditorCopy.unavailablePeerWarning))
            }
            if counterpart.isScopeLocked {
                subItems.append(.message(AgentSessionLinkPairEditorCopy.scopeLockedBadge))
            }
            subItems.append(.separator)
            subItems.append(.action(
                AgentSessionLinkPairEditorCopy.openSessionActionTitle,
                imageSystemName: AgentOversightUICopy.jumpItemIcon,
                accessibilityLabel: "Open \(counterpart.menuLabel)",
                accessibilityHint: AgentOversightUICopy.openHint(counterpart.menuLabel)
            ) {
                actions.openLinkedSession(counterpart.peerEndpoint)
            })
            subItems.append(.action(
                AgentSessionLinkPairEditorCopy.editPermissionsMenuTitle,
                isEnabled: !busyUnlink,
                accessibilityLabel: "Edit permissions with \(counterpart.menuLabel)",
                accessibilityHint: counterpart.fullIdentityDescription
            ) {
                actions.editLinkedPair(counterpart)
            })
            subItems.append(.action(
                AgentSessionLinkPairEditorCopy.unlinkSessionsActionTitle,
                isEnabled: !busyUnlink,
                imageSystemName: busyUnlink ? "hourglass" : nil,
                accessibilityLabel: AgentOversightUICopy.unlinkAccessibilityLabel(counterpart.menuLabel),
                accessibilityValue: busyUnlink ? "In progress" : nil,
                accessibilityHint: counterpart.fullIdentityDescription
            ) {
                actions.unlinkLinkedPair(counterpart)
            })
            let title = "\(counterpart.menuLabel) — \(summary)"
            return .submenu(
                title,
                accessibilityLabel: counterpart.menuLabel,
                accessibilityValue: fullSummary,
                items: subItems
            )
        }

        func unlinkItem(
            _ option: AgentSidebarOversightMenuProps.PeerOption,
            observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
            targetEndpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> StableMenuItem? {
            guard case let .linked(reference, _) = option.relationship else { return nil }
            let busy = busyKeys.contains(.unlink(
                observerEndpoint: observerEndpoint,
                targetEndpoint: targetEndpoint,
                reference: reference
            ))
            return .action(
                option.menuLabel,
                isEnabled: !busy,
                imageSystemName: busy ? "hourglass" : nil,
                accessibilityLabel: AgentOversightUICopy.unlinkAccessibilityLabel(option.menuLabel),
                accessibilityValue: busy ? "In progress" : nil,
                accessibilityHint: option.fullIdentityDescription
            ) {
                actions.unlink(observerEndpoint, targetEndpoint, reference)
            }
        }

        var items: [StableMenuItem] = []

        if !hasTopSections {
            items.append(.header(AgentOversightUICopy.oversightMenuHeader))
        }

        let creatorCombinedIntoSoleCounterpart = menu.creatorIsSoleOverseer && menu.linkedCounterparts.count == 1
        if hasLinkedCounterparts {
            items.append(.header(
                creatorCombinedIntoSoleCounterpart
                    ? AgentOversightUICopy.createdAndOverseenBySectionLabel
                    : AgentSessionLinkPairEditorCopy.linkedSessionsSectionHeader
            ))
            items += menu.linkedCounterparts.map(counterpartSubmenu)
        }
        let creatorCounterpart = menu.creatorSessionID.flatMap { creatorID in
            menu.linkedCounterparts.first { $0.peerSessionID == creatorID }
        }
        let preservedCreatorLabel: String? = if menu.showsCreatedBySection {
            menu.createdByLabel
        } else if menu.creatorIsSoleOverseer, !creatorCombinedIntoSoleCounterpart {
            menu.createdByLabel ?? creatorCounterpart?.menuLabel
        } else {
            nil
        }
        if let creatorLabel = preservedCreatorLabel {
            items.append(.header(AgentOversightUICopy.createdBySectionLabel))
            items.append(.action(
                creatorLabel,
                imageSystemName: AgentOversightUICopy.jumpItemIcon,
                accessibilityHint: AgentOversightUICopy.openHint(creatorLabel)
            ) {
                if let openCreator = actions.openCreator {
                    openCreator()
                } else if let creatorEndpoint = creatorCounterpart?.peerEndpoint {
                    actions.openLinkedSession(creatorEndpoint)
                }
            })
        }

        if hasTopSections {
            items.append(.separator)
        }

        // Intentional directional linking beside the established Oversee shortcuts.
        var linkPairItems: [StableMenuItem] = []
        if let reason = menu.linkIneligibleReason {
            linkPairItems.append(.message(reason))
        }
        if menu.availableLinkPeers.isEmpty, menu.linkIneligibleReason == nil {
            linkPairItems.append(.message(AgentSessionLinkPairEditorCopy.noEligibleLinkPeers))
        } else {
            linkPairItems += menu.availableLinkPeers.map { option in
                let busy = busyKeys.contains(.editPair(
                    firstEndpoint: menu.targetEndpoint,
                    secondEndpoint: option.peerEndpoint
                ))
                return .action(
                    option.menuLabel,
                    isEnabled: !busy && menu.linkIneligibleReason == nil,
                    imageSystemName: busy ? "hourglass" : nil,
                    accessibilityLabel: option.menuLabel,
                    accessibilityValue: busy ? "In progress" : nil,
                    accessibilityHint: option.fullIdentityDescription
                ) {
                    actions.linkWithPeer(option)
                }
            }
        }
        linkPairItems.append(.separator)
        linkPairItems.append(.action(
            AgentOversightUICopy.sessionIDMenuItem,
            isEnabled: menu.linkIneligibleReason == nil
        ) {
            actions.presentLinkPairSessionIDSheet()
        })
        items.append(.submenu(
            AgentSessionLinkPairEditorCopy.linkSessionsMenuTitle,
            accessibilityLabel: AgentSessionLinkPairEditorCopy.linkSessionsMenuTitle,
            accessibilityValue: "\(menu.linkedCounterparts.count) linked; \(menu.availableLinkPeers.count) available",
            items: linkPairItems
        ))

        // "Link overseer" leads "Oversee" — the same top-down hierarchy as the linked sections.
        var overseeByItems: [StableMenuItem] = []
        if let reason = menu.targetIneligibleReason {
            overseeByItems.append(.message(reason))
        }
        if menu.availableObservers.isEmpty, menu.targetIneligibleReason == nil {
            overseeByItems.append(.message(AgentOversightUICopy.noEligibleOverseers))
        } else {
            overseeByItems += menu.availableObservers.map { option in
                let busy = busyKeys.contains(.add(
                    observerEndpoint: option.peerEndpoint,
                    targetEndpoint: menu.targetEndpoint
                ))
                return .action(
                    option.menuLabel,
                    isEnabled: !busy,
                    imageSystemName: busy ? "hourglass" : nil,
                    accessibilityLabel: option.menuLabel,
                    accessibilityValue: busy ? "In progress" : nil,
                    accessibilityHint: option.fullIdentityDescription
                ) {
                    actions.addInbound(option)
                }
            }
        }
        overseeByItems.append(.separator)
        overseeByItems.append(.action(
            AgentOversightUICopy.sessionIDMenuItem,
            isEnabled: menu.targetIneligibleReason == nil
        ) {
            actions.presentChooseOverseerSheet()
        })
        items.append(.submenu(
            AgentOversightUICopy.overseeByTitle,
            accessibilityLabel: AgentOversightUICopy.overseeByTitle,
            accessibilityValue: AgentOversightUICopy.overseeByMenuAccessibilityValue(
                overseenByCount: menu.linkedObservers.count,
                availableCount: menu.availableObservers.count
            ),
            items: overseeByItems
        ))

        var overseeNewItems: [StableMenuItem] = []
        if let reason = menu.observerIneligibleReason {
            overseeNewItems.append(.message(reason))
        }
        if menu.availableTargets.isEmpty, menu.observerIneligibleReason == nil {
            overseeNewItems.append(.message(AgentOversightUICopy.noSessionsToOversee))
        } else {
            overseeNewItems += menu.availableTargets.map { option in
                let busy = busyKeys.contains(.add(
                    observerEndpoint: menu.targetEndpoint,
                    targetEndpoint: option.peerEndpoint
                ))
                return .action(
                    option.menuLabel,
                    isEnabled: !busy && menu.observerIneligibleReason == nil,
                    imageSystemName: busy ? "hourglass" : nil,
                    accessibilityLabel: option.menuLabel,
                    accessibilityValue: busy ? "In progress" : nil,
                    accessibilityHint: option.fullIdentityDescription
                ) {
                    actions.addOutbound(option)
                }
            }
        }
        overseeNewItems.append(.separator)
        overseeNewItems.append(.action(
            AgentOversightUICopy.sessionIDMenuItem,
            isEnabled: menu.observerIneligibleReason == nil
        ) {
            actions.presentChooseTargetSheet()
        })
        items.append(.submenu(
            AgentOversightUICopy.overseeNewTitle,
            accessibilityLabel: AgentOversightUICopy.overseeNewTitle,
            accessibilityValue: AgentOversightUICopy.overseeMenuAccessibilityValue(
                overseeingCount: menu.linkedTargets.count,
                availableCount: menu.availableTargets.count
            ),
            items: overseeNewItems
        ))

        if hasDirectionalUnlink || hasLinkedCounterparts {
            var unlinkItems: [StableMenuItem] = []
            if !menu.linkedObservers.isEmpty {
                unlinkItems.append(.header(AgentOversightUICopy.unlinkOverseerSectionLabel))
                unlinkItems += menu.linkedObservers.compactMap { option in
                    unlinkItem(option, observerEndpoint: option.peerEndpoint, targetEndpoint: menu.targetEndpoint)
                }
            }
            if !menu.linkedTargets.isEmpty {
                unlinkItems.append(.header(AgentOversightUICopy.unlinkOverseenSectionLabel))
                unlinkItems += menu.linkedTargets.compactMap { option in
                    unlinkItem(option, observerEndpoint: menu.targetEndpoint, targetEndpoint: option.peerEndpoint)
                }
            }
            let messagesOnly = menu.linkedCounterparts.filter {
                $0.outboundReference == nil && $0.inboundReference == nil && $0.messagesReference != nil
            }
            if !messagesOnly.isEmpty {
                unlinkItems.append(.header("Unlink messages"))
                unlinkItems += messagesOnly.map { counterpart in
                    let busy = busyKeys.contains(.unlinkPair(
                        firstEndpoint: menu.targetEndpoint,
                        secondEndpoint: counterpart.peerEndpoint
                    ))
                    return .action(
                        counterpart.menuLabel,
                        isEnabled: !busy,
                        imageSystemName: busy ? "hourglass" : nil,
                        accessibilityLabel: AgentOversightUICopy.unlinkAccessibilityLabel(counterpart.menuLabel),
                        accessibilityValue: busy ? "In progress" : nil,
                        accessibilityHint: counterpart.fullIdentityDescription
                    ) {
                        actions.unlinkLinkedPair(counterpart)
                    }
                }
            }
            items.append(.submenu(
                AgentOversightUICopy.unlinkTitle,
                accessibilityLabel: AgentOversightUICopy.unlinkTitle,
                accessibilityValue: AgentOversightUICopy.unlinkMenuAccessibilityValue(
                    linkCount: menu.linkedCounterparts.count
                ),
                items: unlinkItems
            ))
        }

        return items
    }
}
