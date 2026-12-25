import AppKit
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import SwiftUI

private let automaticWakePauseMessage = "Automatic wakes are paused in Settings."

struct AgentStatusIconButton: View {
    let systemImage: String
    let isActive: Bool
    let action: () -> Void
    @ObservedObject private var fontScale = FontScaleManager.shared

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(fontScale.preset.swiftUIFont(sizeAtNormal: 13))
                .foregroundStyle(isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .padding(.horizontal, AgentPillMetrics.horizontalPadding())
                .frame(height: AgentPillMetrics.height())
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: AgentPillMetrics.cornerRadius()))
        }
        .buttonStyle(.plain)
    }
}

struct AgentOperatorPresencePill: View {
    /// What one displayed chat shows. Its actions do nothing once that chat is replaced.
    @MainActor
    struct Presentation {
        fileprivate let presence: WindowOperatorPresence
        let target: WindowOperatorPresence.Target
        /// Nil when this chat does not share presence. It is never shown as Away.
        let state: OperatorPresenceState?
        fileprivate let isCurrent: @MainActor () -> Bool

        var status: String {
            state.map { $0 == .here ? "Here" : "Away" } ?? "Not shared"
        }

        var systemImage: String {
            state == .here ? "person.fill" : state == .away ? "moon.fill" : "person.slash"
        }

        func perform(_ action: (WindowOperatorPresence) -> Void) {
            if isCurrent() { action(presence) }
        }
    }

    @ObservedObject var presence: WindowOperatorPresence
    let tabID: UUID
    @State private var showPopover = false

    var body: some View {
        if let shown = presentation(lookup: WindowOperatorPresence.lookup(windowID:)) {
            AgentStatusIconButton(systemImage: shown.systemImage, isActive: shown.state == .here) { showPopover.toggle() }
                .hoverTooltip("Operator presence: \(shown.status)", .top)
                .accessibilityLabel("Operator presence")
                .accessibilityValue(shown.status)
                .popover(isPresented: $showPopover, arrowEdge: .top) { controls(shown).padding(12) }
                .onChange(of: shown.target) { _, _ in showPopover = false }
        }
    }

    func presentation(lookup: @escaping @MainActor (Int) -> WindowOperatorPresence?) -> Presentation? {
        guard let target = presence.target, target.tabID == tabID, lookup(target.windowID) === presence, presence.isEligible else { return nil }
        return Presentation(
            presence: presence, target: target,
            state: presence.participates ? OperatorPresenceState(rawValue: presence.state) : nil,
            isCurrent: { [presence] in presence.target == target && lookup(target.windowID) === presence }
        )
    }

    private func controls(_ shown: Presentation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let state = shown.state {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: shown.systemImage)
                        .foregroundStyle(state == .here ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state == .here ? "This agent sees you as Here" : "This agent sees you as Away")
                            .font(.headline)
                        if state == .here {
                            TimelineView(.periodic(from: .now, by: 5)) { _ in
                                Text(Self.countdown(presence.remaining))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text("Sending a message here sets Here")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                let actionState: OperatorPresenceState = state == .here ? .away : .here
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        showPopover = false
                        WindowStatesManager.shared.operatorPresenceIndex.performUIAction(actionState)
                    } label: {
                        HStack {
                            Text(actionState == .away ? "I'm Away" : "I'm Back")
                                .fontWeight(.medium)
                            Spacer(minLength: 12)
                            if let shortcut = OperatorPresenceShortcut.shortcut(for: actionState) {
                                Text("\(shortcut)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)

                    Text(
                        actionState == .away
                            ? "Marks all sharing chats Away without waking agents."
                            : "Tells all sharing chats and brings them forward. Idle agents take a turn."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Divider()
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: shown.systemImage)
                        .foregroundStyle(.secondary)
                    Text("This agent can't see your presence")
                        .font(.headline)
                }
            }

            Toggle("Share my presence with this chat", isOn: Binding(
                get: { shown.state != nil },
                set: { share in shown.perform { $0.setSharing(share) } }
            ))
            .toggleStyle(.checkbox)
            .disabled(presence.mode == nil)
        }
        .frame(width: 280, alignment: .leading)
    }

    static func countdown(_ remaining: Duration?) -> String {
        remaining.map { "Away after \(max(1, Int(($0 / .seconds(60)).rounded(.up)))) min without activity" }
            ?? "Stays Here until you choose I'm Away"
    }
}

struct AgentKeepAlivePill: View {
    let props: AgentKeepAlivePillProps?
    @ObservedObject private var settings = GlobalSettingsStore.shared
    @ObservedObject private var fontScale = FontScaleManager.shared
    @State private var showPopover = false
    @State private var refused = false

    private typealias Copy = AgentMonitorPeriodicWakeCopy

    var body: some View {
        let paused = settings.automaticWakesPaused()
        let enabled = !paused && props?.enabled == true
        AgentStatusIconButton(systemImage: enabled ? "clock.fill" : "clock", isActive: enabled) {
            showPopover.toggle()
        }
        .disabled(!paused && props == nil)
        .hoverTooltip(paused ? automaticWakePauseMessage : (props == nil ? Copy.unavailable : Copy.title), .top)
        .accessibilityLabel(Copy.title)
        .accessibilityValue(paused ? automaticWakePauseMessage : accessibilityStatus)
        .accessibilityHint(props == nil ? Copy.unavailable : "")
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                if settings.automaticWakesPaused() {
                    Text(automaticWakePauseMessage).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(Copy.title).font(.headline)
                    if let props {
                        controls(props)
                        if props.requiresOversight {
                            Button(Copy.enableStandalone) { apply(.enabled(true), at: props.endpoint) }
                                .accessibilityHint(Copy.oversightOnly)
                        }
                    }
                    Text(Copy.spend).font(.caption).foregroundStyle(.secondary)
                    if refused || props == nil {
                        Text(Copy.unavailable).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)
        }
        .onChange(of: props?.endpoint) { _, _ in
            showPopover = false
            refused = false
        }
        .onChange(of: showPopover) { _, _ in refused = false }
    }

    private var accessibilityStatus: String {
        guard let props else { return "" }
        if props.requiresOversight { return Copy.oversightOnly }
        return props.enabled ? "On" : "Off"
    }

    private func controls(_ props: AgentKeepAlivePillProps) -> some View {
        HStack(spacing: 8) {
            Toggle(Copy.label, isOn: Binding(
                get: { props.enabled },
                set: { apply(.enabled($0), at: props.endpoint) }
            ))
            .toggleStyle(.checkbox)
            .fixedSize()

            Picker(Copy.intervalLabel, selection: Binding(
                get: { props.intervalSeconds },
                set: { apply(.intervalSeconds($0), at: props.endpoint) }
            )) {
                ForEach(AgentSessionLinkPeriodicWakeInterval.optionsSeconds, id: \.self) { seconds in
                    Text(Copy.optionLabel(seconds: seconds)).tag(seconds)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .disabled(!props.enabled)
            .accessibilityLabel(Copy.intervalLabel)
        }
        .font(fontScale.preset.swiftUIFont(sizeAtNormal: 10))
    }

    private func apply(_ change: AgentSessionLinkExecutionRuntime.PeriodicIdleWakeChange, at endpoint: DomainAgentSessionLinkEndpointIdentity) {
        Task {
            refused = await !AgentSessionLinkRuntimeBridge.shared.setPeriodicIdleWake(change, observerEndpoint: endpoint)
        }
    }
}

/// Compact oversight pill, placed between Workflow and Keep-alive.
///
/// It opens a management popover rather than acting as a one-shot toggle: oversight is
/// session-scoped and survives until explicit or lifecycle revocation, so the user needs a surface
/// that lists both directions and offers Unlink at either end.
struct AgentMonitorPill: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    @ObservedObject var statusPillsUI: AgentStatusPillsUIStore
    @State private var showPopover = false

    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var props: AgentMonitorPillProps {
        statusPillsUI.snapshot.monitor
    }

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.statusPills.monitor")
        #endif
        let cornerRadius = AgentPillMetrics.cornerRadius()
        let height = AgentPillMetrics.height()
        let horizontalPadding = AgentPillMetrics.horizontalPadding()
        let capsule = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                // Status is carried by the glyph and the count text, never by colour alone.
                ForEach(
                    AgentOversightRoleIcon.Role.toolbarRoles(isOverseer: props.isOverseer, hasInbound: props.hasInbound),
                    id: \.self
                ) { role in
                    AgentOversightRoleIcon(role: role, size: fontPreset.scaledClamped(16, min: 14, max: 18))
                        .foregroundStyle(
                            role == .overseer && props.isOverseer
                                ? AgentOversightRoleStyle.overseer : AgentOversightRoleStyle.worker
                        )
                        .accessibilityHidden(true)
                }
                if let outboundCount = props.dashboardOutboundCount {
                    Text("\(outboundCount)")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                        .monospacedDigit()
                        .fixedSize()
                }
                if let inboundCount = props.dashboardInboundCount {
                    // Distinct directional inbound indicator: another session is observing this one.
                    HStack(spacing: 1) {
                        Image(systemName: "arrow.down.left")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .bold))
                        Text("\(inboundCount)")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.orange)
                }
                if !props.messagesPeers.isEmpty {
                    HStack(spacing: 1) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
                        Text("\(props.messagesPeers.count)")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                }
                if props.hasHeldCounterparts {
                    Image(systemName: "pause.circle.fill")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.down")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
            }
            .fixedSize(horizontal: true, vertical: false)
            .lineLimit(1)
            .foregroundStyle(props.isOverseer ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background(.ultraThinMaterial)
            .clipShape(capsule)
            .overlay(
                capsule
                    .stroke(
                        props.hasLinkedCounterparts
                            ? Color.accentColor.opacity(0.4)
                            : Color.secondary.opacity(0.15),
                        lineWidth: props.hasLinkedCounterparts ? 1 : 0.5
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(capsule)
        }
        .buttonStyle(.plain)
        .hoverTooltip("Oversee other Agent sessions in any window", .top)
        .accessibilityLabel("Oversee")
        .accessibilityValue(props.accessibilityValue)
        .accessibilityHint("Opens cross-window session oversight")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            AgentMonitorPopoverView(statusPillsUI: statusPillsUI)
        }
    }
}

// MARK: - Popover

struct AgentMonitorPopoverView: View {
    @ObservedObject var statusPillsUI: AgentStatusPillsUIStore
    @ObservedObject private var settings = GlobalSettingsStore.shared
    private var props: AgentMonitorPillProps {
        statusPillsUI.snapshot.monitor
    }

    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    @StateObject private var sessionIDEditor = AgentMonitorSessionIDEditor(
        readinessChanges: NotificationCenter.default.publisher(for: .agentSessionLinkCandidatesDidChange)
            .map { _ in () }.eraseToAnyPublisher()
    )
    @State private var isWorking = false
    @State private var overseerEnableState = AgentMonitorOverseerEnableState()
    /// One busy gate per generation-qualified row. Navigation, acknowledgement, durable Unlink, and
    /// Auto-wake changes must not race from the same stale projection.
    ///
    /// Keyed by `rowKey` rather than by link ID, and that is the whole point: a relink reuses the
    /// link ID under a new generation, so an action that completes late must write the *retired*
    /// row's key — which nothing renders any more — instead of clearing the replacement's busy
    /// marker or stamping it with a failure that belongs to the row the user already lost.
    @State private var busyRowKeys: Set<String> = []
    /// Persistent per-row feedback for routing, acknowledgement, durable Unlink, and Auto-wake
    /// snooze outcomes. Same generation-qualified keying, for the same reason.
    ///
    /// Widened from a bare string only far enough to tell a failure apart from the one informational
    /// notice a *successful* snooze can carry; the dictionary remains the single row-local message
    /// surface, and none of it is authority.
    @State private var rowFeedbackByRowKey: [String: AgentMonitorRowFeedback] = [:]
    @State private var isRetryingSave = false
    /// Observer-level, deliberately not part of `busyRowKeys`: the passive preference covers every
    /// outbound link at once, so gating it on a row would disable an unrelated row's actions.
    @State private var isChangingAutoWake = false
    @State private var autoWakeFailureMessage: String?
    /// Local disclosure state for the pending-updates detail list. Presentation only: collapsing it
    /// acknowledges nothing, and reopening the popover starts collapsed again.
    @State private var showPendingUpdateDetails = false
    /// The most recent successful Unlink, recoverable for a bounded window. One slot per open
    /// popover: a second Unlink replaces it, and closing the popover drops it.
    @State private var undoSlot: UndoSlot?
    /// Failure text from a rejected recovery attempt. The banner stays until the retry window ends.
    @State private var undoFailureMessage: String?
    @State private var isUndoing = false
    @State private var undoExpiryTask: Task<Void, Never>?
    /// Anchored once per open popover rather than recomputed in `body`, so an unrelated repaint
    /// cannot keep restarting the minute schedule and starve the tick it exists to deliver.
    @State private var freshnessTickAnchor = Date()
    @State private var showLinkPeerSheet = false
    @State private var pairEditorRequest: AgentSessionLinkPairEditorRequest?
    @State private var pendingPairUnlink: PendingPairUnlink?
    @State private var delegationScopes: DelegationScopeRuntime?
    @State private var previewRefreshTask: Task<Void, Never>?

    private struct PendingPairUnlink: Identifiable {
        let id = UUID()
        let rowKey: String
        let snapshot: AgentSessionLinkPairEditorSnapshot
        let expectedReferences: Set<DomainAgentSessionLinkReference>
    }

    private enum Layout {
        /// Wide enough for identity plus the inline action strip; the plan's starting value for live
        /// visual QA.
        static let baseWidth: CGFloat = 500
        static let baseHeight: CGFloat = 430

        /// A lane is one compact two-line block: identity and primary actions above, then task
        /// metadata and its subordinate Auto-wake control sharing the secondary line. Complete lane
        /// blocks use the widest gap so the grouping is legible before the separator is noticed.
        static let laneLineSpacing: CGFloat = 2
        static let laneBlockSpacing: CGFloat = 8
    }

    private var popoverWidth: CGFloat {
        fontPreset.scaledClamped(Layout.baseWidth, max: 660)
    }

    private var popoverHeight: CGFloat {
        fontPreset.scaledClamped(Layout.baseHeight, max: 580)
    }

    private var existingOutboundTargetIDs: Set<UUID> {
        props.existingManagedOutboundTargetIDs
    }

    /// Generation-qualified identity of every visible row, watched so retired rows can drop their
    /// local presentation state.
    private var visibleRowKeys: [String] {
        props.counterparts.map(\.rowKey) + props.outbound.map(\.rowKey) + props.inbound.map(\.rowKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    overseerModeSection
                    Divider()
                    if !props.counterparts.isEmpty {
                        counterpartsSection
                        Divider()
                    }
                    addSection
                    if let delegationScopes {
                        DelegationActiveScopesSection(runtime: delegationScopes)
                    }
                    if props.isOverseer || props.readOnlyAutoApprovalEnabled {
                        Toggle("Auto-approve read-only commands", isOn: Binding(
                            get: { props.readOnlyAutoApprovalEnabled },
                            set: { enabled in
                                guard let endpoint = props.endpoint else { return }
                                Task {
                                    _ = await AgentSessionLinkRuntimeBridge.shared.setReadOnlyAutoApproval(enabled, observer: endpoint)
                                }
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                        .hoverTooltip("Off by default; applies only to one-time command approvals on managed lanes until this session is rebound or the app closes. Allowlist: git --no-pager status/log/diff (log/diff need --no-ext-diff --no-textconv), gh run view, grep. Conductor commands require manual approval because they run workspace-controlled code. Only simple commands without quoting, shell expansion, redirects, or unknown options qualify. Repository tools and configuration must be trusted. Turn off here to revoke immediately; other approvals remain manual.")
                    }
                    if settings.automaticWakesPaused() {
                        Divider()
                        Text(automaticWakePauseMessage).font(.caption).foregroundStyle(.secondary)
                    } else if props.isOverseer {
                        Divider()
                        // Scoped to the controls so the Add field is not re-rendered every minute.
                        TimelineView(.periodic(from: freshnessTickAnchor, by: 60)) { timeline in
                            observerControlsSection(now: timeline.date)
                        }
                    }
                    if props.isOverseer, let pending = props.pendingUpdates, !pending.isEmpty {
                        Divider()
                        pendingUpdatesSection
                    }
                    if let turnBudgetWarning = props.turnBudgetWarning {
                        Divider()
                        Label(turnBudgetWarning, systemImage: "exclamationmark.triangle")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if hasPersistenceContent {
                        Divider()
                        persistenceSection
                    }
                    if !props.recentNotices.isEmpty {
                        Divider()
                        noticesSection
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // Pinned below the scroll area: the row it belongs to is already gone, so the recovery
            // must not depend on where the user happens to be scrolled.
            if let undoSlot {
                Divider()
                undoBanner(undoSlot)
            }
        }
        .frame(width: popoverWidth, height: popoverHeight)
        .accessibilityElement(children: .contain)
        // A relink reuses the link ID under a new generation, so row-local busy and feedback state
        // has to expire with the exact row it was created for rather than following the identifier.
        .onChange(of: visibleRowKeys) { _, _ in
            pruneRetiredRowState()
        }
        .task {
            delegationScopes = await AgentSessionLinkRuntimeBridge.shared.delegationScopes
        }
        .onAppear {
            overseerEnableState.rebind(to: props.endpoint)
            refreshPreview()
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentSessionLinkCandidatesDidChange)) { _ in
            refreshPreview()
        }
        .onChange(of: props.sessionID) { _, _ in refreshPreview() }
        .onChange(of: props.endpoint) { _, endpoint in
            overseerEnableState.rebind(to: endpoint)
            autoWakeFailureMessage = nil
        }
        .onChange(of: existingOutboundTargetIDs) { _, _ in refreshPreview() }
        .onDisappear {
            // Presentation only. The revocation itself already committed and stays committed.
            undoExpiryTask?.cancel()
            undoExpiryTask = nil
            previewRefreshTask?.cancel()
            previewRefreshTask = nil
            overseerEnableState.rebind(to: nil)
        }
        .sheet(isPresented: $showLinkPeerSheet) {
            if let endpoint = props.endpoint {
                AgentOversightSessionIDSheet(
                    title: AgentSessionLinkPairEditorCopy.linkPairSessionIDSheetTitle(
                        session: props.resolvedSelfDisplayName
                    ),
                    fieldAccessibilityLabel: AgentSessionLinkPairEditorCopy.linkPairSessionIDFieldAccessibilityLabel,
                    submitLabel: AgentSessionLinkPairEditorCopy.linkPairSessionIDSubmitButton,
                    resolve: { raw in
                        await AgentSessionLinkPairTransaction.resolveLinkPeerCandidate(
                            rawSessionID: raw,
                            selfEndpoint: endpoint
                        )
                    },
                    submit: { peer in
                        showLinkPeerSheet = false
                        pairEditorRequest = AgentSessionLinkPairEditorRequest(
                            firstEndpoint: endpoint,
                            secondEndpoint: peer.endpoint
                        )
                        return .succeeded
                    },
                    onDismiss: { showLinkPeerSheet = false }
                )
            }
        }
        .sheet(item: $pairEditorRequest) { request in
            AgentSessionLinkPairEditorSheet(request: request) {
                pairEditorRequest = nil
            }
        }
        .alert(
            pendingPairUnlink?.snapshot.unlinkConfirmation.title ?? AgentSessionLinkPairEditorCopy.unlinkSessionsActionTitle,
            isPresented: Binding(
                get: { pendingPairUnlink != nil },
                set: { presented in
                    if !presented { pendingPairUnlink = nil }
                }
            ),
            presenting: pendingPairUnlink
        ) { pending in
            Button(pending.snapshot.unlinkConfirmation.confirmButtonTitle, role: .destructive) {
                confirmPendingPairUnlink(pending)
            }
            Button(pending.snapshot.unlinkConfirmation.cancelButtonTitle, role: .cancel) {
                pendingPairUnlink = nil
            }
        } message: { pending in
            Text(pending.snapshot.unlinkConfirmation.message)
        }
    }

    // MARK: Explicit session-local opt-in

    private var overseerModeSection: some View {
        let enabled = props.isOverseer || props.overseerBootstrapState?.activation != nil
        return VStack(alignment: .leading, spacing: 6) {
            sectionHeader("Overseer mode")
            Button(enabled ? "Overseer mode enabled" : "Enable overseer mode") {
                enableOverseer()
            }
            .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
            .disabled(enabled || props.hasInbound || props.overseerBootstrapState == nil || overseerEnableState.isBusy(for: props.endpoint))
            .accessibilityHint("Enables lane creation for this session without linking an existing session")
            Text("Create overseen lanes without linking an existing session. Enabling applies to this session until the session is rebound, changes ownership, or the app restarts; it grants no authority over existing sessions.")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                .foregroundStyle(.secondary)
            if !enabled, props.hasInbound {
                messageText("Existing oversight relationships retain their current tools. Unlink them before enabling zero-link overseer mode.")
            } else if !enabled, props.overseerBootstrapState == nil {
                messageText("Requires a loaded, user-owned top-level Agent session eligible for oversight.")
            }
            if let failure = overseerEnableState.failure(for: props.endpoint) {
                messageText(failure)
            }
        }
    }

    private func enableOverseer() {
        guard !props.isOverseer, !props.hasInbound, let endpoint = props.endpoint,
              let expected = props.overseerBootstrapState, expected.activation == nil,
              let request = overseerEnableState.begin(for: endpoint)
        else { return }
        Task { @MainActor in
            let enabled = await AgentSessionLinkRuntimeBridge.shared.enableOverseerFromToolbar(
                endpoint: endpoint, expected: expected
            )
            // @State is the live presentation owner; captured props cannot observe a rebind.
            overseerEnableState.complete(request, enabled: enabled)
        }
    }

    // MARK: Add

    private var addSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                sectionHeader("Oversee a session")
                Spacer(minLength: 0)
                Button(AgentSessionLinkPairEditorCopy.linkSessionsButtonTitle) {
                    showLinkPeerSheet = true
                }
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                .disabled(!props.canAdd || props.endpoint == nil || isWorking)
                .hoverTooltip("Link two sessions and choose directional Messages, Observe, or Manage permissions.", .top)
            }

            TextField("Session ID", text: Binding(
                get: { sessionIDEditor.identifierText },
                set: {
                    sessionIDEditor.identifierText = $0
                    refreshPreview()
                }
            ))
            .textFieldStyle(.roundedBorder)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
            .accessibilityLabel("Session ID to oversee")
            .onSubmit { submit() }

            HStack(spacing: 6) {
                Button("Paste from Clipboard") { pasteFromClipboard() }
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .accessibilityHint("Pastes a copied session ID")

                Button("Retry") { refreshPreview() }
                    .disabled(sessionIDEditor.identifierText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isWorking)

                Spacer(minLength: 0)

                Button("Oversee session") { submit() }
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                    .disabled(!props.canAdd || sessionIDEditor.preview == nil || isWorking)
                    .hoverTooltip(AgentMonitorOversightDisclosure.boundary, .top)
            }

            if let reason = props.canAddReason {
                if reason != AgentSessionLinkEndpointEligibility.roleDeniedReason {
                    messageText(reason)
                }
            } else if let validationMessage = sessionIDEditor.validationMessage {
                messageText(validationMessage)
            }

            if let preview = sessionIDEditor.preview {
                previewRow(preview)
            }
        }
    }

    private func previewRow(_ preview: AgentMonitorResolvedPreview) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                AgentMonitorStatusIndicator(status: preview.status, fontPreset: fontPreset)
                Text(preview.displayName)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                    .lineLimit(1)
                Text(preview.shortID)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(.secondary)
                    .monospaced()
            }
            Text(preview.detailLine)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .agentOversightPreviewSurface()
        .hoverTooltip(preview.fullID, .top)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(preview.accessibilityLabel)
    }

    // MARK: Unified Counterparts List

    private var counterpartsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader(AgentSessionLinkPairEditorCopy.linkedSessionsSectionHeader)
            TimelineView(.periodic(from: freshnessTickAnchor, by: 60)) { timeline in
                counterpartsList(now: timeline.date)
            }
        }
    }

    private func counterpartsList(now: Date) -> some View {
        let rows = props.counterparts
        return VStack(alignment: .leading, spacing: Layout.laneBlockSpacing) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, counterpart in
                AgentMonitorCounterpartRow(
                    counterpart: counterpart,
                    selfDisplayName: props.resolvedSelfDisplayName,
                    masterAutoWakeEnabled: props.autoWakeOnUpdatesEnabled,
                    isLaneAutoWakeSelected: props.autoWakeTargetSessionIDs.contains(counterpart.peerSessionID),
                    isChangingAutoWake: isChangingAutoWake,
                    autoWakeUnavailableReason: props.autoWakeUnavailableReason,
                    hasUnsavedPersistenceWarning: props.hasUnsavedPersistenceWarning,
                    isBusy: busyRowKeys.contains(counterpart.rowKey)
                        || (counterpart.outbound.map { busyRowKeys.contains($0.rowKey) } ?? false),
                    feedback: rowFeedbackByRowKey[counterpart.rowKey]
                        ?? counterpart.outbound.flatMap { rowFeedbackByRowKey[$0.rowKey] },
                    now: now,
                    fontPreset: fontPreset,
                    onOpen: {
                        routeToAgent(rowKey: counterpart.rowKey, route: counterpart.peerRoute)
                    },
                    onEdit: {
                        guard let endpoint = props.endpoint else { return }
                        pairEditorRequest = AgentSessionLinkPairEditorRequest(
                            firstEndpoint: endpoint,
                            secondEndpoint: counterpart.peerEndpoint
                        )
                    },
                    onUnlink: {
                        unlinkCounterpart(counterpart)
                    },
                    onMarkSeen: { outbound in markSeen(outbound) },
                    onSetLaneAutoWake: { outbound, enabled in setLaneAutoWake(outbound, enabled: enabled) },
                    onMutateSnooze: { outbound, command in mutateAutoWakeSnooze(outbound, command: command) },
                    onResumeTurnBudget: { target, hold in resumeTurnBudget(counterpart: target, hold: hold) }
                )
                if AgentMonitorLaneGrouping.drawsSeparator(afterLaneAt: index, of: rows.count) {
                    laneBlockSeparator
                }
            }
        }
    }

    private func resumeTurnBudget(
        counterpart: AgentMonitorPillProps.Counterpart,
        hold: AgentMonitorPillProps.TurnBudgetHold
    ) {
        let rowKey = counterpart.rowKey
        guard !busyRowKeys.contains(rowKey) else { return }
        busyRowKeys.insert(rowKey)
        rowFeedbackByRowKey.removeValue(forKey: rowKey)
        Task { @MainActor in
            defer { busyRowKeys.remove(rowKey) }
            let outcome = await AgentSessionLinkRuntimeBridge.shared.resumeTurnBudget(
                pair: hold.pair,
                expectedRevision: hold.revision,
                expectedUsed: hold.used
            )
            switch outcome {
            case .resumed, .disabled:
                break
            case .stale:
                setRowFeedback(rowKey, .notice("Turn budget state changed before Resume applied; view refreshed."))
            case .unavailable:
                setRowFeedback(rowKey, .failure("Could not reset turn usage right now. Automatic turns remain paused."))
            }
        }
    }

    private func unlinkCounterpart(_ counterpart: AgentMonitorPillProps.Counterpart) {
        let rowKey = counterpart.rowKey
        guard !busyRowKeys.contains(rowKey) else { return }
        guard let endpoint = props.endpoint else {
            setRowFeedback(rowKey, .failure(AgentMonitorAutoWakeCopy.unavailableMessage))
            return
        }
        // Only a single unilateral, user-owned (unscoped) legacy Manage link may use the bounded
        // Undo banner. Scoped links and multi-record / Messages / Observe pairs require explicit
        // whole-pair confirmation listing every supporting record being removed.
        if counterpart.allowsLegacyUnscopedUndoOnUnlink {
            if let outbound = counterpart.outbound {
                unlinkOutbound(outbound)
                return
            }
            if let inbound = counterpart.inbound {
                let targetSessionID = props.sessionID
                performUnlink(
                    rowKey: rowKey,
                    prepareUndo: {
                        guard let targetSessionID else { return nil }
                        let restore = await AgentSessionLinkRuntimeBridge.shared
                            .autoWakeTargetSelection(observerSessionID: inbound.observerSessionID)
                            .contains(targetSessionID)
                        return UndoSlot(
                            direction: .inbound,
                            observerSessionID: inbound.observerSessionID,
                            targetSessionID: targetSessionID,
                            displayName: inbound.displayName,
                            restoreAutoWakeSelection: restore
                        )
                    }
                ) {
                    await AgentSessionLinkRuntimeBridge.shared.stopMonitorLink(
                        observerEndpoint: inbound.observerEndpoint,
                        targetEndpoint: endpoint,
                        expectedReference: DomainAgentSessionLinkReference(
                            linkID: inbound.linkID,
                            generation: inbound.generation
                        )
                    )
                }
                return
            }
        }
        let displayedRefs = counterpart.allLiveReferences
        beginRowAction(rowKey)
        Task {
            let prepared = await AgentSessionLinkPairTransaction.prepare(
                first: endpoint,
                second: counterpart.peerEndpoint
            )
            busyRowKeys.remove(rowKey)
            switch prepared {
            case let .success(snapshot):
                let expected = displayedRefs.isEmpty ? snapshot.liveGrantReferences : displayedRefs
                pendingPairUnlink = PendingPairUnlink(
                    rowKey: rowKey,
                    snapshot: snapshot,
                    expectedReferences: expected
                )
            case let .failure(failure):
                setRowFeedback(rowKey, .failure(failure.message))
            }
        }
    }

    private func confirmPendingPairUnlink(_ pending: PendingPairUnlink) {
        pendingPairUnlink = nil
        let rowKey = pending.rowKey
        guard !busyRowKeys.contains(rowKey) else { return }
        beginRowAction(rowKey)
        Task {
            let outcome = await AgentSessionLinkPairTransaction.unlink(
                first: pending.snapshot.firstEndpoint,
                second: pending.snapshot.secondEndpoint,
                expectedReferences: pending.expectedReferences,
                expectedPairState: pending.snapshot.pairState,
                expectedPairReview: pending.snapshot.pairReview,
                expectedPairAssertions: pending.snapshot.pairAssertions
            )
            busyRowKeys.remove(rowKey)
            setRowFeedback(rowKey, outcome.failureMessage.map(AgentMonitorRowFeedback.failure))
        }
    }

    /// Deliberately lighter than the `Divider()` this popover draws between sections: Linked sessions
    /// is one section, and a full-weight rule inside it would read as several.
    private var laneBlockSeparator: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor).opacity(0.5))
            .frame(height: 1)
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }

    /// Session-level wake controls, visible only while this session oversees another.
    private func observerControlsSection(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                autoWakeToggle
                if !props.autoWakeOnUpdatesEnabled {
                    Button(
                        currentOutboundTargetsAreAllSelected
                            ? AgentMonitorAutoWakeCopy.deselectAll
                            : AgentMonitorAutoWakeCopy.selectAll
                    ) {
                        setAllCurrentAutoWakeTargets(selected: !currentOutboundTargetsAreAllSelected)
                    }
                    .buttonStyle(.plain)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(Color.accentColor)
                    .disabled(isChangingAutoWake || props.autoWakeUnavailableReason != nil)
                }
            }
            routineWakeIntervalRow(now: now)
            if let reason = props.autoWakeUnavailableReason {
                messageText(reason)
            }
            if let autoWakeFailureMessage {
                messageText(autoWakeFailureMessage)
            }
        }
    }

    /// The binding reads `props`, never local state: the setting lives on the session and is
    /// republished after it settles. A checkbox that flipped optimistically would show the user a
    /// value the session had refused to take.
    private var currentOutboundTargetsAreAllSelected: Bool {
        props.outbound.allSatisfy { props.autoWakeTargetSessionIDs.contains($0.targetSessionID) }
    }

    /// Routine interval picker and countdown; zero represents no delay.
    private func routineWakeIntervalRow(now: Date) -> some View {
        let controlsDisabled = isChangingAutoWake || props.autoWakeUnavailableReason != nil
        return HStack(spacing: 8) {
            Text(AgentMonitorRoutineWakeCopy.limitLabel)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10))

            Picker(AgentMonitorRoutineWakeCopy.intervalLabel, selection: Binding(
                get: {
                    AgentSessionLinkRoutineWakeInterval.pickerSeconds(
                        enabled: props.routineWakeIntervalEnabled, seconds: props.routineWakeIntervalSeconds
                    )
                },
                set: {
                    let selection = AgentSessionLinkRoutineWakeInterval.pickerSelection(
                        $0, retaining: props.routineWakeIntervalSeconds
                    )
                    setRoutineWakeInterval(enabled: selection.enabled, seconds: selection.seconds)
                }
            )) {
                Text(AgentMonitorRoutineWakeCopy.noDelayLabel).tag(0)
                ForEach(AgentSessionLinkRoutineWakeInterval.optionsSeconds, id: \.self) { seconds in
                    Text(AgentMonitorRoutineWakeCopy.optionLabel(seconds: seconds)).tag(seconds)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            .fixedSize()
            .disabled(controlsDisabled)
            .hoverTooltip(AgentMonitorRoutineWakeCopy.tooltip, .top)
            .accessibilityLabel(AgentMonitorRoutineWakeCopy.intervalAccessibilityLabel)

            if let countdown = AgentMonitorRoutineWakeCopy.countdown(
                deferredUntil: props.pendingUpdates?.routineWakeDeferredUntil,
                now: now
            ) {
                Text(countdown)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .hoverTooltip(AgentMonitorRoutineWakeCopy.countdownTooltip, .top)
                    .accessibilityLabel(countdown)
            }
            Spacer(minLength: 0)
        }
    }

    /// The compact pending-updates block: what is queued, and the one-shot that processes it.
    ///
    /// Counts come from the runtime projection rather than these rows, so the section says exactly
    /// what the canonical queue holds.
    @ViewBuilder
    private var pendingUpdatesSection: some View {
        let pending = props.pendingUpdates ?? AgentMonitorPendingUpdates.empty
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                sectionHeader(AgentMonitorPendingUpdatesCopy.header)
                Spacer(minLength: 6)
                wakeNowButton(pending)
            }
            Text(AgentMonitorPendingUpdatesCopy.summary(
                updateCount: pending.updateCount,
                sessionCount: pending.sessionCount,
                hasOverflow: pending.hasUnattributedOverflow
            ))
            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            .foregroundStyle(.secondary)
            .lineLimit(2)
            if pending.wakeNowRefusal == .claudeSizeFailure {
                Text(AgentMonitorWakeNowRefusal.claudeSizeFailure.message)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(.secondary)
            }
            if !pending.groups.isEmpty {
                DisclosureGroup(
                    AgentMonitorPendingUpdatesCopy.detailsLabel,
                    isExpanded: $showPendingUpdateDetails
                ) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(pending.groups) { group in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(group.title)
                                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                ForEach(Array(group.items.enumerated()), id: \.offset) { _, item in
                                    Text(AgentMonitorPendingUpdatesCopy.item(item))
                                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.top, 2)
                }
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            }
        }
    }

    private func wakeNowButton(_ pending: AgentMonitorPendingUpdates) -> some View {
        let refusal = pending.wakeNowRefusal
        let isDisabled = refusal != nil
            || isChangingAutoWake
            || props.autoWakeUnavailableReason != nil
        return Button(AgentMonitorPendingUpdatesCopy.wakeNowLabel) {
            wakeNowForPendingUpdates()
        }
        .buttonStyle(.plain)
        .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
        .foregroundStyle(isDisabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.accentColor))
        .disabled(isDisabled)
        .hoverTooltip(refusal?.message ?? AgentMonitorPendingUpdatesCopy.wakeNowTooltip, .top)
        .accessibilityLabel(AgentMonitorPendingUpdatesCopy.wakeNowLabel)
        .accessibilityHint(refusal?.message ?? AgentMonitorPendingUpdatesCopy.wakeNowTooltip)
    }

    private var autoWakeToggle: some View {
        Toggle(AgentMonitorAutoWakeCopy.label, isOn: Binding(
            get: { props.autoWakeOnUpdatesEnabled },
            set: { setAutoWakeOnUpdates($0) }
        ))
        .toggleStyle(.checkbox)
        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
        // Disabled only while a write is in flight, or while the exact session cannot take one at
        // all. A merely ineligible or unlinked observer keeps an editable, saved setting.
        .disabled(isChangingAutoWake || props.autoWakeUnavailableReason != nil)
        .fixedSize()
        .hoverTooltip(AgentMonitorAutoWakeCopy.tooltip, .top)
        .accessibilityLabel(AgentMonitorAutoWakeCopy.accessibilityLabel)
        .accessibilityValue(props.autoWakeOnUpdatesEnabled ? "On" : "Off")
        .accessibilityHint(
            props.autoWakeUnavailableReason ?? AgentMonitorAutoWakeCopy.accessibilityHint
        )
    }

    private var noticesSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                sectionHeader("Recent endings")
                Spacer(minLength: 0)
                // Addressed by exact incarnation: notices belong to the endpoint they were recorded
                // for, so a duplicate live incarnation of this UUID must not dismiss another's.
                dismissButton(label: "Dismiss recent oversight endings")
            }
            ForEach(props.recentNotices) { notice in
                Text(notice.message)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Pieces

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
            .foregroundStyle(.secondary)
    }

    private func messageText(_ message: String) -> some View {
        Text(message)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isStaticText)
    }

    // MARK: Persistence

    private var hasPersistenceContent: Bool {
        props.persistence.noticeMessage != nil
            || !props.persistence.warnings.isEmpty
            || props.persistence.hasPendingCleanupRetry
    }

    /// Aggregate durable-oversight state. Deliberately names no session and shows no identifier:
    /// this text is broadcast to every window, and the only actionable content is what the user can
    /// do about it.
    private var persistenceSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                sectionHeader("Saved oversight")
                Spacer(minLength: 0)
                if !props.persistence.warnings.isEmpty {
                    dismissButton(label: "Dismiss saved oversight warnings")
                }
            }
            if let notice = props.persistence.noticeMessage {
                messageText(notice)
            }
            ForEach(props.persistence.warnings) { warning in
                messageText(warning.message)
                if warning.canRetrySessionSettlement {
                    Button("Retry session settlement") {
                        guard !isRetryingSave else { return }
                        isRetryingSave = true
                        Task {
                            await AgentSessionLinkRuntimeBridge.shared.retrySessionSettlement(warningID: warning.id)
                            isRetryingSave = false
                        }
                    }
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                    .disabled(isRetryingSave)
                    .accessibilityHint("Retries saving and releasing the original Agent session resources")
                }
            }
            if props.persistence.hasPendingCleanupRetry {
                Button("Retry saving") {
                    guard !isRetryingSave else { return }
                    isRetryingSave = true
                    Task {
                        await AgentSessionLinkRuntimeBridge.shared.retryPendingIntentCleanup()
                        isRetryingSave = false
                    }
                }
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                .disabled(isRetryingSave)
                .accessibilityHint("Retries updating saved oversight links")
            }
        }
    }

    /// Clears the rendered endpoint notices **and** the app warnings currently on screen.
    ///
    /// It deliberately does not discard pending cleanup: the disk work is still owed, and **Retry
    /// saving** is how the user asks for it. Clearing the message must not clear the obligation.
    private func dismissButton(label: String) -> some View {
        let endpoint = props.recentNotices.isEmpty ? nil : props.endpoint
        let warningIDs = Set(props.persistence.warnings.map(\.id))
        return Button("Dismiss") {
            Task {
                await AgentSessionLinkRuntimeBridge.shared.dismissPersistenceWarnings(ids: warningIDs)
                guard let endpoint else { return }
                // Addressed by exact incarnation: notices belong to the endpoint they were recorded for,
                // so a duplicate live incarnation of this UUID must not dismiss another's.
                await AgentSessionLinkRuntimeBridge.shared.dismissNotices(forEndpoint: endpoint)
            }
        }
        .buttonStyle(.plain)
        .font(fontPreset.swiftUIFont(sizeAtNormal: 10))
        .foregroundStyle(.secondary)
        .accessibilityLabel(label)
    }

    // MARK: Unlink recovery

    /// UI-only capture of the relationship a successful Unlink just removed.
    ///
    /// It deliberately carries the canonical session pair and nothing else. The old link ID and
    /// generation are inputs to Stop only: recovery runs the ordinary Add transaction and mints a
    /// *fresh* link, so naming the retired reference here would imply a resurrection that never
    /// happens.
    private struct UndoSlot: Identifiable, Equatable {
        let id = UUID()
        let direction: AgentMonitorUnlinkUndo.Direction
        let observerSessionID: UUID
        let targetSessionID: UUID
        let displayName: String
        let restoreAutoWakeSelection: Bool

        var message: String {
            AgentMonitorUnlinkUndo.message(direction: direction, displayName: displayName)
        }

        var undoAccessibilityLabel: String {
            AgentMonitorUnlinkUndo.undoAccessibilityLabel(direction: direction, displayName: displayName)
        }
    }

    private func undoBanner(_ slot: UndoSlot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(slot.message)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .fixedSize(horizontal: false, vertical: true)
                if let undoFailureMessage {
                    messageText(undoFailureMessage)
                }
            }
            Spacer(minLength: 0)
            if isUndoing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Re-linking")
            }
            Button("Undo") {
                performUndo(slot)
            }
            .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
            .disabled(isUndoing)
            .hoverTooltip(AgentMonitorUnlinkUndo.undoTooltip, .top)
            .accessibilityLabel(slot.undoAccessibilityLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial)
        .accessibilityElement(children: .contain)
    }

    /// Offers one bounded recovery window, replacing any earlier one.
    ///
    /// The clock starts when Stop *completed*, not when the user clicked: a slow durable removal
    /// must not silently consume the window it earned.
    private func presentUndo(_ slot: UndoSlot) {
        undoExpiryTask?.cancel()
        undoFailureMessage = nil
        isUndoing = false
        undoSlot = slot
        startUndoExpiry(for: slot.id)
    }

    private func startUndoExpiry(for slotID: UUID) {
        undoExpiryTask?.cancel()
        undoExpiryTask = Task {
            // Monotonic by construction: a wall-clock change cannot shorten or extend the window.
            try? await Task.sleep(for: AgentMonitorUnlinkUndo.window)
            guard !Task.isCancelled, undoSlot?.id == slotID else { return }
            undoSlot = nil
            undoFailureMessage = nil
            undoExpiryTask = nil
        }
    }

    /// Recovers by creating a new link through the ordinary Add entry point.
    ///
    /// Nothing about the retired grant is restored: it has a new reference and generation, and
    /// unread, cursors, delivery, and Auto-wake lane state all start fresh. `.alreadyLinked` counts
    /// as recovered because the user's goal — the relationship exists again — is satisfied.
    private func performUndo(_ slot: UndoSlot) {
        guard !isUndoing else { return }
        isUndoing = true
        undoFailureMessage = nil
        undoExpiryTask?.cancel()
        undoExpiryTask = nil
        Task {
            let outcome = await AgentSessionLinkRuntimeBridge.shared.addMonitorLink(
                observerSessionID: slot.observerSessionID,
                rawTargetSessionID: slot.targetSessionID.uuidString
            )
            isUndoing = false
            guard undoSlot?.id == slot.id else { return }
            switch outcome {
            case .added, .alreadyLinked:
                if slot.restoreAutoWakeSelection {
                    _ = await AgentSessionLinkRuntimeBridge.shared.restoreAutoWakeTargetSelection(
                        targetSessionID: slot.targetSessionID,
                        observerSessionID: slot.observerSessionID
                    )
                }
                undoSlot = nil
                undoFailureMessage = nil
            case .failed, .rejected:
                // The endpoint may have closed or become ineligible in the meantime. Report it
                // honestly and give the user one more bounded window to retry.
                undoFailureMessage = outcome.failureMessage
                startUndoExpiry(for: slot.id)
            }
        }
    }

    // MARK: Actions

    private func pasteFromClipboard() {
        let pasted = NSPasteboard.general.string(forType: .string) ?? ""
        sessionIDEditor.identifierText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        refreshPreview()
    }

    private func refreshPreview() {
        previewRefreshTask?.cancel()
        previewRefreshTask = nil
        let trimmed = sessionIDEditor.identifierText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            sessionIDEditor.preview = nil
            sessionIDEditor.validationMessage = nil
            return
        }
        let observerID = props.sessionID
        let outboundIDs = existingOutboundTargetIDs
        previewRefreshTask = Task {
            let resolved = await AgentSessionLinkRuntimeBridge.shared.resolvePreview(
                observerSessionID: observerID,
                rawTargetSessionID: trimmed,
                existingOutboundTargetIDs: outboundIDs
            )
            guard !Task.isCancelled,
                  sessionIDEditor.identifierText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed,
                  props.sessionID == observerID,
                  existingOutboundTargetIDs == outboundIDs
            else { return }
            switch resolved {
            case let .success(preview):
                sessionIDEditor.preview = preview
                sessionIDEditor.validationMessage = nil
            case let .failure(failure):
                sessionIDEditor.preview = nil
                sessionIDEditor.validationMessage = failure.uiMessage
            }
        }
    }

    /// Marks one exact row busy and clears whatever it was last saying.
    ///
    /// Callers capture the returned key and use it for the completion, so an action that outlives its
    /// row settles against the identity it started on and never the replacement's.
    @discardableResult
    private func beginRowAction(_ rowKey: String) -> String {
        busyRowKeys.insert(rowKey)
        setRowFeedback(rowKey, nil)
        return rowKey
    }

    /// Replaces one row's persistent feedback, announcing it exactly once when it is new.
    ///
    /// The announcement lives here rather than in `body` on purpose: a timeline tick, a scroll, or
    /// any other recomputation must not repeat it, and replacing or clearing the value is what resets
    /// the announcement identity.
    private func setRowFeedback(_ rowKey: String, _ feedback: AgentMonitorRowFeedback?) {
        guard rowFeedbackByRowKey[rowKey] != feedback else { return }
        guard let feedback else {
            rowFeedbackByRowKey.removeValue(forKey: rowKey)
            return
        }
        rowFeedbackByRowKey[rowKey] = feedback
        announce(feedback)
    }

    /// Speaks one row-local outcome once.
    ///
    /// A failure interrupts, because the action the user just took did not happen. An informational
    /// notice does not: “the current wake already started” reports a *successful* snooze and has no
    /// business preempting whatever VoiceOver is saying.
    private func announce(_ feedback: AgentMonitorRowFeedback) {
        let element: Any = if let window = NSApplication.shared.keyWindow {
            window
        } else {
            NSApplication.shared
        }
        let priority: NSAccessibilityPriorityLevel = feedback.isFailure ? .high : .medium
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: feedback.message,
                .priority: priority.rawValue
            ]
        )
    }

    /// Drops busy markers and feedback for rows whose exact generation is gone.
    ///
    /// This is also what collects the state a late completion wrote against a retired key, so the
    /// two dictionaries stay bounded by what is actually on screen.
    private func pruneRetiredRowState() {
        let live = Set(visibleRowKeys)
        busyRowKeys.formIntersection(live)
        rowFeedbackByRowKey = rowFeedbackByRowKey.filter { live.contains($0.key) }
    }

    /// Routes one exact generation-qualified row and keeps navigation mutually exclusive with every
    /// other action on that row. Outbound and inbound navigation therefore share identical failure
    /// feedback without making either complete row a hit target.
    private func routeToAgent(rowKey: String, route: AgentSessionDeepLinkRoute?) {
        guard !busyRowKeys.contains(rowKey) else { return }
        guard let route else {
            setRowFeedback(rowKey, .failure(AgentMonitorRowActionCopy.viewFailureMessage))
            return
        }
        let rowKey = beginRowAction(rowKey)
        Task {
            let result = await AppDeepLinkRouter.shared.route(agentSession: route, canReadRunningTranscript: true)
            busyRowKeys.remove(rowKey)
            switch result {
            case .routed:
                setRowFeedback(rowKey, nil)
            case let .workspaceSwitchBlocked(message):
                let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
                let reason: String = if let trimmed, !trimmed.isEmpty {
                    trimmed
                } else {
                    "RepoPrompt couldn\u{2019}t switch to that Agent session\u{2019}s workspace."
                }
                setRowFeedback(rowKey, .failure(reason))
            case .blockedByActiveDifferentSession:
                setRowFeedback(rowKey, .failure(
                    "That tab is actively running another Agent session. Try again after it finishes."
                ))
            case .workspaceUnavailable, .tabUnavailable, .sessionUnavailable, .sessionMismatch:
                setRowFeedback(rowKey, .failure("That Agent session is no longer available."))
            }
        }
    }

    /// Requests one exact lane's Auto-wake snooze change and renders whatever the runtime settles on.
    ///
    /// Addressed with the row's own generation-qualified reference, so a stale row cannot authorize a
    /// mutation against the lane that replaced it. Nothing is applied optimistically: the authoritative
    /// repaint supplies the new state, and the only thing this records locally is the outcome the row
    /// has to explain.
    private func mutateAutoWakeSnooze(
        _ row: AgentMonitorPillProps.Outbound,
        command: AgentSessionLinkAutoWakeSnoozeCommand
    ) {
        guard !busyRowKeys.contains(row.rowKey) else { return }
        guard let observerEndpoint = props.endpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .snoozeMutate, reason: .uiMissingEndpoint)
            setRowFeedback(
                row.rowKey,
                .failure(AgentMonitorAutoWakeSnoozeCopy.unavailableMessage)
            )
            return
        }
        let rowKey = beginRowAction(row.rowKey)
        let reference = DomainAgentSessionLinkReference(
            linkID: row.linkID,
            generation: row.generation
        )
        Task {
            let result = await AgentSessionLinkRuntimeBridge.shared.mutateAutoWakeSnooze(
                observerEndpoint: observerEndpoint,
                targetSessionID: row.targetSessionID,
                expectedReference: reference,
                command: command,
                origin: .user
            )
            busyRowKeys.remove(rowKey)
            switch result {
            case let .success(outcome):
                // Reported only for a set or extension. A clear that arrives too late removed the
                // snooze it was asked to remove, so telling the user the current call could not be
                // retracted would describe a failure that did not happen.
                let appliesToLaterUpdatesOnly = outcome.currentDispatchAlreadyStarted
                    && command != .clear
                setRowFeedback(
                    rowKey,
                    appliesToLaterUpdatesOnly
                        ? .notice(AgentMonitorAutoWakeSnoozeCopy.currentDispatchAlreadyStarted)
                        : nil
                )
            case let .failure(failure):
                setRowFeedback(
                    rowKey,
                    .failure(AgentMonitorAutoWakeSnoozeCopy.failureMessage(failure))
                )
            }
        }
    }

    /// Acknowledges new activity without touching status or authority.
    private func markSeen(_ row: AgentMonitorPillProps.Outbound) {
        guard !busyRowKeys.contains(row.rowKey) else { return }
        guard let observerEndpoint = props.endpoint else {
            setRowFeedback(row.rowKey, .failure("That oversight link is no longer active."))
            return
        }
        let rowKey = beginRowAction(row.rowKey)
        let reference = DomainAgentSessionLinkReference(
            linkID: row.linkID,
            generation: row.generation
        )
        Task {
            let outcome = await AgentSessionLinkRuntimeBridge.shared.markMonitorActivitySeen(
                observerEndpoint: observerEndpoint,
                targetSessionID: row.targetSessionID,
                expectedReference: reference
            )
            busyRowKeys.remove(rowKey)
            setRowFeedback(rowKey, outcome.failureMessage.map(AgentMonitorRowFeedback.failure))
        }
    }

    /// Requests an auto-wake change and renders whatever the session settles on.
    ///
    /// Addressed to the exact incarnation this projection was published to: a duplicate live
    /// incarnation of the same session UUID must not have its setting changed from another window's
    /// dashboard. Nothing here touches link authority, and turning it *on* starts nothing by itself —
    /// it only permits the coordinator to reserve one follow-up when actionable content is pending.
    private func setAutoWakeOnUpdates(_ enabled: Bool) {
        guard !isChangingAutoWake else { return }
        guard let observerEndpoint = props.endpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .automaticUpdates, reason: .uiMissingEndpoint)
            autoWakeFailureMessage = AgentMonitorAutoWakeCopy.unavailableMessage
            return
        }
        isChangingAutoWake = true
        autoWakeFailureMessage = nil
        Task {
            let outcome = await AgentSessionLinkRuntimeBridge.shared.setAutoWakeOnOversightUpdates(
                enabled,
                observerEndpoint: observerEndpoint
            )
            isChangingAutoWake = false
            autoWakeFailureMessage = outcome.failureMessage
        }
    }

    /// Writes the routine-interval preference and renders whatever the session settles on.
    ///
    /// Synchronous, and the bindings read `props`, so nothing is rendered optimistically.
    private func setRoutineWakeInterval(enabled: Bool, seconds: Int) {
        guard !isChangingAutoWake else { return }
        guard let observerEndpoint = props.endpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .routineInterval, reason: .uiMissingEndpoint)
            autoWakeFailureMessage = AgentMonitorAutoWakeCopy.unavailableMessage
            return
        }
        isChangingAutoWake = true
        autoWakeFailureMessage = nil
        Task {
            let applied = await AgentSessionLinkRuntimeBridge.shared.setRoutineWakeInterval(
                enabled: enabled,
                seconds: seconds,
                observerEndpoint: observerEndpoint
            )
            isChangingAutoWake = false
            autoWakeFailureMessage = applied ? nil : AgentMonitorAutoWakeCopy.unavailableMessage
        }
    }

    /// Requests one manual wake and reports only what the coordinator decided.
    ///
    /// A refusal reuses the observer-level message surface; a successful reservation says nothing,
    /// because the pending section is about to show it.
    private func wakeNowForPendingUpdates() {
        guard let observerEndpoint = props.endpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .wakeNow, reason: .uiMissingEndpoint)
            autoWakeFailureMessage = AgentMonitorAutoWakeCopy.unavailableMessage
            return
        }
        Task {
            let outcome = await AgentSessionLinkRuntimeBridge.shared
                .wakeNowForPendingOversightUpdates(observerEndpoint: observerEndpoint)
            autoWakeFailureMessage = outcome.refusal?.message
        }
    }

    private func setLaneAutoWake(_ row: AgentMonitorPillProps.Outbound, enabled: Bool) {
        var selected = props.autoWakeTargetSessionIDs
        if enabled {
            selected.insert(row.targetSessionID)
        } else {
            selected.remove(row.targetSessionID)
        }
        setAutoWakeTargets(selected)
    }

    private func setAllCurrentAutoWakeTargets(selected: Bool) {
        var targetIDs = props.autoWakeTargetSessionIDs
        let current = Set(props.outbound.map(\.targetSessionID))
        if selected {
            targetIDs.formUnion(current)
        } else {
            targetIDs.subtract(current)
        }
        setAutoWakeTargets(targetIDs)
    }

    private func setAutoWakeTargets(_ targetSessionIDs: Set<UUID>) {
        guard !isChangingAutoWake else { return }
        guard let observerEndpoint = props.endpoint else {
            AgentSessionLinkAutoWakeDiagnostics.wakePolicyRefused(operation: .selectedTargets, reason: .uiMissingEndpoint)
            autoWakeFailureMessage = AgentMonitorAutoWakeCopy.unavailableMessage
            return
        }
        isChangingAutoWake = true
        autoWakeFailureMessage = nil
        Task {
            let outcome = await AgentSessionLinkRuntimeBridge.shared.setAutoWakeTargetSelection(
                targetSessionIDs: targetSessionIDs,
                observerEndpoint: observerEndpoint
            )
            isChangingAutoWake = false
            autoWakeFailureMessage = outcome.failureMessage
        }
    }

    private func unlinkOutbound(_ row: AgentMonitorPillProps.Outbound) {
        let undoSlot = props.sessionID.map { observerSessionID in
            UndoSlot(
                direction: .outbound,
                observerSessionID: observerSessionID,
                targetSessionID: row.targetSessionID,
                displayName: row.displayName,
                restoreAutoWakeSelection: props.autoWakeTargetSessionIDs.contains(row.targetSessionID)
            )
        }
        performUnlink(
            rowKey: row.rowKey,
            prepareUndo: { undoSlot }
        ) {
            guard let observerEndpoint = props.endpoint else { return .alreadyStopped }
            return await AgentSessionLinkRuntimeBridge.shared.stopMonitorLink(
                observerEndpoint: observerEndpoint,
                targetEndpoint: row.targetEndpoint,
                expectedReference: DomainAgentSessionLinkReference(
                    linkID: row.linkID,
                    generation: row.generation
                )
            )
        }
    }

    /// Revokes immediately, then offers recovery only for the outcome that proves this action
    /// performed the removal.
    ///
    /// `.failed` removed nothing and `.stoppedNotSaved` is not settled, so there is no removal to
    /// undo; `.alreadyStopped` means some other path removed it, and offering to recreate a link this
    /// click did not end would be a different decision than the one the user made.
    private func performUnlink(
        rowKey: String,
        prepareUndo: @escaping () async -> UndoSlot?,
        action: @escaping () async -> AgentMonitorStopOutcome
    ) {
        guard !busyRowKeys.contains(rowKey) else { return }
        beginRowAction(rowKey)
        Task {
            let undo = await prepareUndo()
            let outcome = await action()
            busyRowKeys.remove(rowKey)
            // A row that is still linked keeps this message; the saving section covers one that is not.
            setRowFeedback(rowKey, outcome.failureMessage.map(AgentMonitorRowFeedback.failure))
            if outcome == .stopped, let undo {
                presentUndo(undo)
            }
        }
    }

    private func submit() {
        guard props.canAdd, sessionIDEditor.preview != nil, !isWorking, let observerSessionID = props.sessionID else { return }
        let raw = sessionIDEditor.identifierText.trimmingCharacters(in: .whitespacesAndNewlines)
        isWorking = true
        Task {
            // Re-resolve at submit so the confirmation dialog and the Add both name the same
            // exact endpoint — the preview captured earlier may have been superseded by a
            // rebind while the user was deciding.
            let managedOutboundIDs = Set(
                props.outbound.filter { $0.level == .manage }.map(\.targetSessionID)
            )
            let resolved = await AgentSessionLinkRuntimeBridge.shared.resolveTargetCandidate(
                observerSessionID: observerSessionID,
                rawTargetSessionID: raw,
                existingOutboundTargetIDs: managedOutboundIDs
            )
            guard case let .success(candidate) = resolved else {
                isWorking = false
                if case let .failure(failure) = resolved {
                    sessionIDEditor.preview = nil
                    // Already linked in this direction is done — clear the field with no
                    // error and no dialog, matching the sidebar Session-ID sheets.
                    if failure == .alreadyMonitoring {
                        sessionIDEditor.identifierText = ""
                        sessionIDEditor.validationMessage = nil
                    } else {
                        sessionIDEditor.validationMessage = failure.uiMessage
                    }
                }
                return
            }
            guard let observerEndpoint = props.endpoint else {
                isWorking = false
                sessionIDEditor.preview = nil
                sessionIDEditor.validationMessage = AgentMonitorAutoWakeCopy.unavailableMessage
                return
            }
            let suppress = AgentOversightLinkConfirmation.shouldSkipConfirmation(for: .legacyOverseeShortcut)
            switch await AgentSessionLinkPairTransaction.evaluateLegacyOverseeShortcut(
                observer: observerEndpoint,
                target: candidate.domainEndpoint,
                suppressConfirmation: suppress
            ) {
            case .routeToPairEditor:
                isWorking = false
                sessionIDEditor.identifierText = ""
                sessionIDEditor.preview = nil
                sessionIDEditor.validationMessage = nil
                pairEditorRequest = AgentSessionLinkPairEditorRequest(
                    firstEndpoint: observerEndpoint,
                    secondEndpoint: candidate.domainEndpoint
                )
                return
            case .appliedDirectly, .alreadyLinked:
                isWorking = false
                sessionIDEditor.identifierText = ""
                sessionIDEditor.preview = nil
                sessionIDEditor.validationMessage = nil
                return
            case let .failed(message):
                isWorking = false
                sessionIDEditor.validationMessage = message
                sessionIDEditor.preview = nil
                return
            case .proceedWithLegacyConfirmation:
                break
            }
            // Shared UI confirmation gate — the same dialog the sidebar Session-ID and menu
            // paths present. Undo (performUndo) intentionally does not pass through here.
            let observerName = await AgentSessionLinkRuntimeBridge.shared
                .liveCandidateDisplayName(for: observerEndpoint)
                ?? AgentMonitorSessionIDFormatter.short(observerEndpoint.sessionID)
            let confirmed = await AgentOversightLinkConfirmation.confirm(
                observerLabel: observerName,
                targetLabel: candidate.resolvedDisplayName,
                windowID: observerEndpoint.windowID
            )
            guard confirmed else {
                isWorking = false
                return
            }
            // Re-verify pair state and execute Add atomically inside ONE establishment lane so a
            // reverse-only or Messages link arriving while the dialog was open routes to the editor.
            switch await AgentSessionLinkPairTransaction.evaluateLegacyOverseeShortcut(
                observer: observerEndpoint,
                target: candidate.domainEndpoint,
                suppressConfirmation: true
            ) {
            case .routeToPairEditor:
                isWorking = false
                sessionIDEditor.identifierText = ""
                sessionIDEditor.preview = nil
                sessionIDEditor.validationMessage = nil
                pairEditorRequest = AgentSessionLinkPairEditorRequest(
                    firstEndpoint: observerEndpoint,
                    secondEndpoint: candidate.domainEndpoint
                )
            case .appliedDirectly, .alreadyLinked, .proceedWithLegacyConfirmation:
                isWorking = false
                sessionIDEditor.identifierText = ""
                sessionIDEditor.preview = nil
                sessionIDEditor.validationMessage = nil
            case let .failed(message):
                isWorking = false
                sessionIDEditor.validationMessage = message
                sessionIDEditor.preview = nil
            }
        }
    }
}

// MARK: - Lane grouping

/// Where the Overseeing list is allowed to draw a rule.
///
/// The rule carries one claim: a complete lane block ended and the next begins. A lane block is the
/// identity line plus the shared metadata and Auto-wake line, so a rule may never fall inside one —
/// a rule above a lane's own snooze control would present that control as an entry with no lane. It
/// also never follows the last lane, because the popover already draws a `Divider()` where
/// the section ends and a second rule immediately above it reads as an empty lane.
enum AgentMonitorLaneGrouping {
    static func drawsSeparator(afterLaneAt index: Int, of count: Int) -> Bool {
        index >= 0 && index < count - 1
    }
}

// MARK: - Linked-section order

/// The linked-direction sections the popover can show, in display order.
///
/// "Overseen by" leads "Overseeing" whenever both render — the hierarchy reads top-down: the
/// session's own overseers first, then the sessions it oversees. Same order the sidebar
/// oversight menu and its Unlink submenu draw.
enum AgentMonitorPopoverLinkedSection: Hashable {
    case inbound
    case outbound

    static func displayOrder(hasInbound: Bool, hasOutbound: Bool) -> [AgentMonitorPopoverLinkedSection] {
        var sections: [AgentMonitorPopoverLinkedSection] = []
        if hasInbound { sections.append(.inbound) }
        if hasOutbound { sections.append(.outbound) }
        return sections
    }
}

// MARK: - Status indicator

/// The status mark shared by the resolved preview and every outbound row.
///
/// It is a *status* vocabulary, not a transport control: the former `play.circle`/`pause.circle`
/// pair read as buttons the user could press, and Idle is not “paused”. Shape distinguishes all four
/// states without colour, the adjacent status word remains the primary semantic label, and the mark
/// itself is decorative for VoiceOver so the state is spoken once through the row value.
///
/// Composition is the descriptor's (`marks(reduceMotion:)`); only geometry and colour are the view's.
/// Reduce Motion therefore drops one element — the pulse — and cannot flatten Running into the same
/// bare dot as Waiting.
struct AgentMonitorStatusIndicator: View {
    let status: AgentMonitorLinkStatus
    let fontPreset: FontScalePreset

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var descriptor: AgentMonitorStatusIndicatorDescriptor {
        status.indicator
    }

    /// Stable layout box, so rows never shift as a target changes state.
    private var frameSize: CGFloat {
        fontPreset.scaledClamped(14, max: 20)
    }

    private var tint: Color {
        switch descriptor.tone {
        case .live: .green
        case .neutral: .secondary
        case .attention: .orange
        case .dimmed: Color.secondary.opacity(0.55)
        }
    }

    /// The static ring Running always wears. Sized so the pulse can start from it rather than cross
    /// it, and so the whole animation stays inside the layout box.
    private var haloDiameter: CGFloat {
        frameSize * 0.78
    }

    var body: some View {
        ZStack {
            ForEach(descriptor.marks(reduceMotion: reduceMotion), id: \.self) { mark in
                markBody(mark)
            }
        }
        .frame(width: frameSize, height: frameSize)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func markBody(_ mark: AgentMonitorStatusIndicatorDescriptor.Mark) -> some View {
        switch mark {
        case .pulse:
            // Absent from the mark list rather than hidden while running, so nothing retains a
            // repeating animation once the target stops running, the row disappears, or Reduce
            // Motion is on.
            AgentMonitorStatusPulse(tint: tint, diameter: haloDiameter)
        case .halo:
            Circle()
                .stroke(tint.opacity(0.5), lineWidth: 1)
                .frame(width: haloDiameter, height: haloDiameter)
        case .dot:
            Circle()
                .fill(tint)
                .frame(width: frameSize * 0.46, height: frameSize * 0.46)
        case .ring:
            Circle()
                .stroke(tint, lineWidth: 1.5)
                .frame(width: frameSize * 0.5, height: frameSize * 0.5)
        case .dashedRing:
            Circle()
                .stroke(tint, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                .frame(width: frameSize * 0.55, height: frameSize * 0.55)
        case .slash:
            Rectangle()
                .fill(tint)
                .frame(width: frameSize * 0.62, height: 1)
                .rotationEffect(.degrees(-45))
        }
    }
}

/// The running halo. Its own view so appearing/disappearing starts and ends the animation, with no
/// timer, task, or bridge state involved.
private struct AgentMonitorStatusPulse: View {
    let tint: Color
    let diameter: CGFloat

    @State private var isExpanded = false

    var body: some View {
        Circle()
            .stroke(tint, lineWidth: 1)
            .frame(width: diameter, height: diameter)
            .scaleEffect(isExpanded ? 1.25 : 1)
            .opacity(isExpanded ? 0 : 0.35)
            .animation(.easeOut(duration: 1.4).repeatForever(autoreverses: false), value: isExpanded)
            .onAppear { isExpanded = true }
            .onDisappear { isExpanded = false }
    }
}
