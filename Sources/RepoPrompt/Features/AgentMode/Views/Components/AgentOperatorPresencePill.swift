import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import SwiftUI

struct AgentOperatorPresencePill: View {
    /// What one displayed chat shows. Its actions do nothing once that chat is replaced.
    struct Presentation: Identifiable {
        fileprivate let presence: WindowOperatorPresence
        let target: WindowOperatorPresence.Target
        let indicator: AgentPresenceIndicator
        fileprivate let isCurrent: @MainActor () -> Bool

        var id: UInt64 {
            target.presentationGeneration
        }

        var status: String {
            indicator.status
        }

        var systemImage: String {
            indicator.systemImage
        }

        @MainActor
        func perform(_ action: (WindowOperatorPresence) -> Void) {
            if isCurrent() { action(presence) }
        }
    }

    @ObservedObject var presence: WindowOperatorPresence
    let tabID: UUID
    @State private var displayed: Presentation?

    var body: some View {
        if let shown = presentation(lookup: WindowOperatorPresence.lookup(windowID:)) {
            AgentStatusIconButton(icon: PresenceIcon(indicator: shown.indicator), isActive: shown.indicator.state == .here) {
                displayed = shown
            }
            .hoverTooltip(shown.indicator.label, .top)
            .accessibilityLabel(shown.indicator.label)
            .popover(item: $displayed, arrowEdge: .top) { opened in
                PresencePopover(presence: opened.presence, shown: opened, displayed: $displayed)
            }
            .onChange(of: shown.target) { _, _ in displayed = nil }
            .onDisappear { displayed = nil }
        }
    }

    func presentation(lookup: @escaping @MainActor (Int) -> WindowOperatorPresence?) -> Presentation? {
        guard let target = presence.target, target.tabID == tabID, lookup(target.windowID) === presence, presence.isEligible else { return nil }
        return Presentation(
            presence: presence, target: target,
            indicator: AgentPresenceIndicator(state: presence.participates ? presence.globalState : nil),
            isCurrent: { [presence] in presence.target == target && lookup(target.windowID) === presence && presence.isEligible }
        )
    }
}

private struct PresenceIcon: View {
    let indicator: AgentPresenceIndicator

    var body: some View {
        Image(systemName: indicator.systemImage)
            .overlay(alignment: .topTrailing) {
                if indicator.showsSleepBadge {
                    Image(systemName: "zzz")
                        .font(.system(size: 8, weight: .bold))
                        .offset(x: 6, y: -3)
                }
            }
            .accessibilityHidden(true)
    }
}

private struct PresencePopover: View {
    typealias Presentation = AgentOperatorPresencePill.Presentation
    @ObservedObject var presence: WindowOperatorPresence
    let shown: Presentation
    @Binding var displayed: Presentation?
    @State private var announcing: OperatorPresenceState?
    @State private var preview: WindowOperatorPresence.AnnouncementPreview?
    @State private var announcementNotice: String?

    private var isCurrent: Bool {
        displayed?.target == shown.target && shown.isCurrent()
    }

    private var state: OperatorPresenceState? {
        isCurrent && presence.participates ? presence.globalState : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("My presence").font(.headline).accessibilityAddTraits(.isHeader)
            if let announcing, announcing == state {
                if let preview {
                    PresenceConfirmationPane(
                        choice: AgentPresenceConfirmation(state: preview.state, thisChatCount: preview.thisChatCount, allCount: preview.allCount),
                        currentState: { state }, cancel: cancel
                    ) { allSubscribers in
                        guard !Task.isCancelled, self.announcing == announcing, state == preview.state else { return }
                        let requested = await presence.announce(preview, allSubscribers: allSubscribers)
                        guard !Task.isCancelled, state == preview.state else { return }
                        let expected = allSubscribers ? preview.allCount : preview.thisChatCount
                        if requested < expected {
                            cancel()
                            announcementNotice = "Requested wakes for \(requested) of \(expected) agents."
                        } else {
                            displayed = nil
                        }
                    }
                } else {
                    ProgressView("Checking idle agents…")
                        .controlSize(.small)
                        .task { await loadPreview(for: announcing) }
                    Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                }
            } else {
                let shared = state
                AgentPresenceControls(
                    shared: shared, canShare: presence.mode != nil,
                    setSharing: { share in
                        if displayed?.target == shown.target { shown.perform { $0.setSharing(share) } }
                    },
                    setState: { value in
                        guard shared != nil, state == shared else { return }
                        WindowStatesManager.shared.operatorPresenceIndex.performUIAction(value)
                    },
                    announce: {
                        guard state == shared else { return }
                        announcementNotice = nil
                        announcing = shared
                    }
                )
                if shared != nil, let announcementNotice {
                    Text(announcementNotice).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 264, alignment: .leading)
        .padding(14)
        .onChange(of: state) { _, _ in cancel() }
        .onDisappear(perform: cancel)
    }

    private func cancel() {
        announcing = nil
        preview = nil
        announcementNotice = nil
    }

    private func loadPreview(for requested: OperatorPresenceState) async {
        guard !Task.isCancelled, state == requested else { return }
        let result = await presence.announcementPreview()
        guard !Task.isCancelled, announcing == requested, state == requested else { return }
        guard let result, result.state == requested else { return cancel() }
        preview = result
    }
}

struct AgentPresenceControls: View {
    let shared: OperatorPresenceState?
    let canShare: Bool
    let setSharing: (Bool) -> Void
    let setState: (OperatorPresenceState) -> Void
    let announce: () -> Void

    var body: some View {
        if let shared {
            HStack(spacing: 2) {
                segment(.here, selected: shared)
                segment(.away, selected: shared)
            }
            .padding(3)
            .background(.quaternary, in: Capsule())
        }
        Toggle(isOn: Binding(get: { shared != nil }, set: setSharing)) {
            Text("Share with this chat").frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .disabled(!canShare)
        if let shared {
            Divider()
            Button(action: announce) {
                HStack {
                    Image(systemName: "megaphone").accessibilityHidden(true)
                    Text("Announce I’m \(shared.rawValue)…")
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func segment(_ value: OperatorPresenceState, selected: OperatorPresenceState) -> some View {
        let active = selected == value
        return Button {
            if !active { setState(value) }
        } label: {
            HStack(spacing: 9) {
                PresenceIcon(indicator: AgentPresenceIndicator(state: value))
                Text(value == .here ? "I’m Here" : "I’m Away").fontWeight(.medium)
            }
            .frame(maxWidth: .infinity, minHeight: 28)
            .foregroundStyle(active ? Color.white : Color.primary)
            .background(active ? Color.accentColor : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct PresenceConfirmationPane: View {
    @State var choice: AgentPresenceConfirmation
    let currentState: () -> OperatorPresenceState?
    let cancel: () -> Void
    let wake: @MainActor (Bool) async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(choice.question).fixedSize(horizontal: false, vertical: true)
            Picker(choice.question, selection: $choice.allSubscribers) {
                Text("Only this chat").tag(false)
                Text("All subscribers").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(choice.wakeTitle) {
                    guard choice.canConfirm else { return }
                    if !choice.confirm(currentState: currentState()) { cancel() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!choice.canConfirm)
            }
        }
        .disabled(choice.isConfirmed)
        .task(id: choice.isConfirmed) { [choice] in
            if choice.isConfirmed, !Task.isCancelled { await wake(choice.allSubscribers) }
        }
    }
}
