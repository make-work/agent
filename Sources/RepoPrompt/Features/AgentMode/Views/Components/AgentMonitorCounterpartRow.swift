import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import SwiftUI

/// Renders one unified inspector row per linked counterpart session.
///
/// Status, New unread badge, lane Auto-wake checkbox, and Snooze controls appear ONLY when
/// `counterpart.showsObservationControls` is true (the current session observes the counterpart).
/// Open, Edit, and Unlink remain separate controls with exact endpoint addressing.
struct AgentMonitorCounterpartRow: View {
    let counterpart: AgentMonitorPillProps.Counterpart
    let selfDisplayName: String
    let masterAutoWakeEnabled: Bool
    let isLaneAutoWakeSelected: Bool
    let isChangingAutoWake: Bool
    let autoWakeUnavailableReason: String?
    let hasUnsavedPersistenceWarning: Bool
    let isBusy: Bool
    let feedback: AgentMonitorRowFeedback?
    let now: Date
    let fontPreset: FontScalePreset

    let onOpen: () -> Void
    let onEdit: () -> Void
    let onUnlink: () -> Void
    let onMarkSeen: ((AgentMonitorPillProps.Outbound) -> Void)?
    let onSetLaneAutoWake: ((AgentMonitorPillProps.Outbound, Bool) -> Void)?
    let onMutateSnooze: ((AgentMonitorPillProps.Outbound, AgentSessionLinkAutoWakeSnoozeCommand) -> Void)?
    var onResumeTurnBudget: ((AgentMonitorPillProps.Counterpart, AgentMonitorPillProps.TurnBudgetHold) -> Void)?

    var body: some View {
        let directionSummary = counterpart.compactDirectionSummary(selfName: selfDisplayName)
        VStack(alignment: .leading, spacing: 3) {
            // Line 1: optional observation status + peer identity/Open + optional New + separate Edit/Unlink
            HStack(spacing: 6) {
                if let outbound = counterpart.outbound {
                    AgentMonitorStatusIndicator(status: outbound.status, fontPreset: fontPreset)
                        .hoverTooltip(outbound.status.tooltip, .top)
                } else {
                    Image(systemName: counterpart.inbound != nil ? "arrow.down.left" : "bubble.left.and.bubble.right")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                        .foregroundStyle(counterpart.inbound != nil ? .orange : .secondary)
                        .accessibilityHidden(true)
                }

                Button(action: onOpen) {
                    Text(counterpart.outbound?.locationDisplayLabel ?? counterpart.displayName)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .contentShape(Rectangle())
                .disabled(isBusy || counterpart.peerRoute == nil)
                .hoverTooltip(
                    counterpart.peerRoute == nil
                        ? AgentMonitorRowActionCopy.viewDisabledTooltip
                        : AgentMonitorRowActionCopy.viewTooltip,
                    .top
                )
                .accessibilityLabel(counterpart.openActionLabel)

                if let outbound = counterpart.outbound, outbound.hasUnreadActivity, let onMarkSeen {
                    Button {
                        onMarkSeen(outbound)
                    } label: {
                        Text(AgentMonitorRowActionCopy.unreadBadge)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.18))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .hoverTooltip(AgentMonitorRowActionCopy.unreadTooltip, .top)
                    .accessibilityLabel(outbound.markSeenActionLabel)
                }

                Spacer(minLength: 6)

                if let outbound = counterpart.outbound, !masterAutoWakeEnabled, let onSetLaneAutoWake {
                    Toggle(AgentMonitorAutoWakeCopy.laneLabel, isOn: Binding(
                        get: { isLaneAutoWakeSelected },
                        set: { onSetLaneAutoWake(outbound, $0) }
                    ))
                    .toggleStyle(.checkbox)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .fixedSize()
                    .disabled(isBusy || isChangingAutoWake || autoWakeUnavailableReason != nil)
                    .accessibilityLabel("Auto-wake for \(outbound.displayName)")
                }

                Button(action: onEdit) {
                    Text(AgentSessionLinkPairEditorCopy.editLinkActionTitle)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(isBusy)
                .hoverTooltip("Edit directional permissions for this pair", .top)
                .accessibilityLabel(counterpart.editActionLabel)
                .fixedSize()

                Button(action: onUnlink) {
                    Label("Unlink", systemImage: "link.badge.minus")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                        .labelStyle(.titleAndIcon)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(isBusy)
                .hoverTooltip(AgentMonitorRowActionCopy.unlinkTooltip, .top)
                .accessibilityLabel(counterpart.unlinkActionLabel)
                .fixedSize()
            }

            // Line 2: Directional permission label (always naming both directions for asymmetric pairs)
            HStack(spacing: 6) {
                Text(directionSummary)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .hoverTooltip(counterpart.fullDirectionSummary(selfName: selfDisplayName), .top)

                if counterpart.isScopeLocked {
                    Text(AgentSessionLinkPairEditorCopy.scopeLockedBadge)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .hoverTooltip(AgentSessionLinkPairEditorCopy.scopeLockedExplanation, .top)
                }

                Spacer(minLength: 0)
            }

            // Line 3: Metadata + Snooze (observation metadata & snooze ONLY when current side observes)
            if let outbound = counterpart.outbound {
                HStack(spacing: 6) {
                    Text(outbound.taskMetadataLine(now: now))
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .hoverTooltip("\(outbound.identityTooltip)\n\(outbound.activityTooltip)", .top)
                    Spacer(minLength: 6)
                    if let onMutateSnooze {
                        snoozeView(outbound, onMutateSnooze: onMutateSnooze)
                            .layoutPriority(1)
                    }
                }
            } else {
                let meta = [counterpart.providerDisplayName, counterpart.shortID]
                    .compactMap { value -> String? in
                        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
                        return trimmed
                    }
                    .joined(separator: " · ")
                if !meta.isEmpty {
                    Text(meta)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .hoverTooltip(counterpart.fullID, .top)
                }
            }

            if let hold = counterpart.turnBudgetHold {
                HStack(spacing: 6) {
                    Label(hold.statusBadgeText, systemImage: "pause.circle.fill")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .hoverTooltip(hold.detailLabel, .top)

                    Text(hold.detailLabel)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if let onResumeTurnBudget {
                        Button("Resume") {
                            onResumeTurnBudget(counterpart, hold)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
                        .disabled(isBusy)
                        .hoverTooltip("Reset this pair's automatic turn count and reevaluate pending work once.", .top)
                        .accessibilityLabel(counterpart.resumeActionLabel)
                    }
                }
            }
            if counterpart.isUnavailable {
                Label(AgentSessionLinkPairEditorCopy.unavailablePeerWarning, systemImage: "exclamationmark.triangle")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(.orange)
            }
            if hasUnsavedPersistenceWarning {
                Label(AgentSessionLinkPairEditorCopy.unsavedLinkWarning, systemImage: "exclamationmark.circle")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(.secondary)
            }
            if let feedback {
                Text(feedback.message)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isStaticText)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityValue(counterpart.accessibilityDescription(selfName: selfDisplayName))
    }

    @ViewBuilder
    private func snoozeView(
        _ row: AgentMonitorPillProps.Outbound,
        onMutateSnooze: @escaping (AgentMonitorPillProps.Outbound, AgentSessionLinkAutoWakeSnoozeCommand) -> Void
    ) -> some View {
        let durations = row.availableSnoozeDurationSeconds(now: now)
        let offersMenu = row.isAutoWakeEffectivelySelected && !durations.isEmpty
        if row.autoWakeSnooze != nil || offersMenu {
            HStack(spacing: 6) {
                if let snooze = row.autoWakeSnooze {
                    Text(AgentMonitorAutoWakeSnoozeCopy.subrow(snooze, now: now))
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityLabel("Status Auto-wake snooze")
                        .accessibilityValue(
                            AgentMonitorAutoWakeSnoozeCopy.accessibilityValue(snooze, now: now)
                        )
                        .accessibilityHint(AgentMonitorAutoWakeSnoozeCopy.accessibilityHint)
                    Button(AgentMonitorAutoWakeSnoozeCopy.clearLabel) {
                        onMutateSnooze(row, .clear)
                    }
                    .buttonStyle(.plain)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(Color.accentColor)
                    .disabled(isBusy)
                    .accessibilityLabel(row.clearSnoozeActionLabel)
                }
                if offersMenu {
                    Menu {
                        ForEach(durations, id: \.self) { seconds in
                            Button(row.snoozeOptionLabel(seconds: seconds, now: now)) {
                                onMutateSnooze(row, .set(durationSeconds: seconds))
                            }
                            .accessibilityLabel(row.snoozeActionLabel(seconds: seconds, now: now))
                        }
                    } label: {
                        Label(AgentMonitorAutoWakeSnoozeCopy.menuLabel, systemImage: "moon.zzz")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.mini)
                    .fixedSize()
                    .disabled(isBusy)
                    .hoverTooltip(AgentMonitorAutoWakeSnoozeCopy.menuTooltip, .top)
                    .accessibilityLabel(row.snoozeMenuAccessibilityLabel)
                    .accessibilityHint(AgentMonitorAutoWakeSnoozeCopy.accessibilityHint)
                }
            }
        }
    }
}
