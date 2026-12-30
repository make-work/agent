import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptInstrumentation
import SwiftUI

/// Keep VM observation in the chrome sibling. Unrelated VM publications must not
/// resubmit the cached composer content, regardless of SwiftUI's equality path.
struct AgentProviderSwitchPresentation<Content: View>: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    let viewModel: AgentModeViewModel?
    let tabID: UUID?
    let content: Content
    let bannerGap: CGFloat
    @Binding var bannerHeight: CGFloat

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.providerSwitchPresentation")
        #endif
        VStack(spacing: 0) {
            if let viewModel {
                // A tab change can leave the measured height unchanged. Let the
                // mounted chrome report its height for both visible and empty tabs.
                AgentProviderSwitchChrome(viewModel: viewModel, tabID: tabID)
                    .background(GeometryReader { geometry in
                        Color.clear.onAppear { bannerHeight = geometry.size.height }
                            .onChange(of: geometry.size.height) { _, height in bannerHeight = height }
                    })
                    .zIndex(2)
            } else {
                Color.clear.frame(height: 0)
                    .onAppear { bannerHeight = 0 }
            }
            if bannerGap > 0 {
                Color.clear
                    .frame(height: bannerGap)
                    .allowsHitTesting(false)
            }
            content.zIndex(1)
        }
    }
}

/// The sheet anchor is unconditional even when no session/banner exists. Broad VM
/// publications may update this leaf, but must not resubmit its composer sibling.
private struct AgentProviderSwitchChrome: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    @ObservedObject var viewModel: AgentModeViewModel
    let tabID: UUID?

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.providerSwitchChrome")
        #endif
        let banner = viewModel.providerSwitchBannerProjection(forTabID: tabID)
        VStack(spacing: 0) {
            if let banner {
                AgentProviderSwitchBanner(
                    banner: banner,
                    onDismissBackgroundOutcome: { viewModel.providerSwitchBackgroundOutcome = nil },
                    onBannerAction: { discard in
                        viewModel.requestProviderSwitchBannerAction(forTabID: banner.tabID, discard: discard)
                    }
                )
                ClaudeOverflowRecoveryBanner(
                    state: banner.claudeOverflow.state,
                    onContinueFresh: { holdID in
                        await viewModel.continueFreshAfterClaudeOverflow(tabID: banner.tabID, expectedHoldID: holdID)
                    }
                )
                .id(banner.binding)
            }
        }
        .sheet(isPresented: Binding(
            get: { viewModel.isProviderSwitchPreviewPresented(forTabID: tabID) },
            set: { if !$0 { viewModel.cancelProviderSwitchPreview() } }
        )) {
            AgentProviderSwitchPreview(viewModel: viewModel)
        }
    }
}

private extension View {
    func providerSwitchBannerStyle() -> some View {
        font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 24)
            .padding(.bottom, 8)
    }
}

private struct ClaudeOverflowRecoveryBanner: View {
    let state: AgentSessionHandoffRuntime.ClaudeOverflowBannerProjection.State
    let onContinueFresh: @MainActor (UUID) async -> Bool
    @State private var preparing = false
    @State private var refused = false

    var body: some View {
        switch state {
        case .none:
            EmptyView()
        case .prepared:
            Text("Fresh Claude conversation prepared. Send a new message to continue; Auto-wake is paused until then.")
                .providerSwitchBannerStyle()
        case .recovering:
            VStack(alignment: .leading, spacing: 6) {
                Text("Recovering Claude context… Auto-wake is paused.")
            }
            .providerSwitchBannerStyle()
        case let .offerContinueFresh(holdID, isBusy):
            VStack(alignment: .leading, spacing: 6) {
                Text("Claude rejected the request because of a size limit. Auto-wake is paused.")
                Text("Your next message can start a fresh Claude conversation without replaying prior work.")
                Button("Continue fresh in this session") {
                    preparing = true
                    refused = false
                    Task {
                        refused = await !onContinueFresh(holdID)
                        preparing = false
                    }
                }
                .disabled(preparing || isBusy)
                if refused {
                    Text("Couldn't prepare a fresh conversation. Check that the session is idle and try again.")
                }
            }
            .providerSwitchBannerStyle()
        }
    }
}

extension AgentSessionHandoffRuntime.ProviderSwitchBannerProjection {
    var pendingHandoverText: String? {
        guard hasPendingDelivery, !isUnconfirmed else { return nil }
        let scope: String
        switch handoverMode {
        case .history: scope = "the full history"
        case .newestTurns: scope = "recent turns"
        case .summary: scope = "a summary"
        case nil: return "Review the handover for \(selectedAgentDisplayName) before sending."
        }
        return "Your next message to \(selectedAgentDisplayName) includes \(scope)."
    }
}

private struct AgentProviderSwitchBanner: View {
    let banner: AgentSessionHandoffRuntime.ProviderSwitchBannerProjection
    let onDismissBackgroundOutcome: () -> Void
    let onBannerAction: (Bool) -> Void

    var body: some View {
        if banner.isCompletingInBackground {
            HStack {
                ProgressView().controlSize(.small)
                if let destination = banner.switchingTo {
                    Text("Switching to \(destination)…")
                } else {
                    Text("Finishing change…")
                }
            }
            .providerSwitchBannerStyle()
        }
        if banner.showBackgroundFailureOutcome {
            HStack {
                Text("Change didn't finish. Check this chat before trying again.")
                Button("OK") { onDismissBackgroundOutcome() }
            }
            .providerSwitchBannerStyle()
        }
        if banner.hasPendingDelivery, !banner.isCompletingInBackground {
            VStack(alignment: .leading, spacing: 6) {
                if banner.isUnconfirmed {
                    Text("Switch not confirmed").font(.headline)
                    Text("\(banner.selectedAgentDisplayName) may already have the handover.")
                    Text("Your last message may be included in the handover history, and the new provider may act on it.")
                } else if let disclosure = banner.pendingHandoverText {
                    Text(disclosure)
                }
                HStack {
                    Button("Review") {
                        onBannerAction(false)
                    }
                    Button("Discard handover") {
                        onBannerAction(true)
                    }
                    .disabled(!banner.canDiscard)
                }
                .disabled(banner.hasMutationInFlight)
            }
            .providerSwitchBannerStyle()
        }
    }
}

struct AgentProviderSwitchPreview: View {
    @ObservedObject var viewModel: AgentModeViewModel
    @State private var showsPayload = false
    @State private var payload = ""
    /// Local arm state only — never persisted. Keyed on switch identity so a same-identity
    /// preview rebuild keeps the arm but a different destination/model/session drops it.
    @State private var armedPreviewKey: String?

    private func forceKey(_ preview: AgentModeViewModel.ProviderSwitchPreview) -> String {
        "\(preview.tabID.uuidString)|\(preview.destination.rawValue)|\(preview.model)|\(preview.isReview)"
    }

    /// View-only copy: never echo transport errors or agent-directed refusal text.
    static func blockerText(_ reason: String) -> String {
        if reason == AgentSessionLinkSendFailure.providerHandoverNeedsReview.message {
            return "The handover needs review. Cancel and review it again, or discard it when available."
        }
        if reason == "computer_use_armed" {
            return "Turn off Computer Use before switching."
        }
        if reason == AgentModeViewModel.SendBlocker.pendingSelfCompact.rawValue {
            return "RepoPrompt can't confirm that this chat's last compaction finished cleanly. Cancel, send a message and wait for the reply, then try again."
        }
        return "Switch is unavailable while this chat is busy or needs attention. You can cancel and try again later."
    }

    static func unavailableText(_ reason: String) -> String {
        switch reason {
        case "the last turn alone doesn't fit": "The last turn alone doesn't fit."
        case "no room for a summary": "There is no room for a summary."
        case "the summary is too large": "The summary is too large."
        case "the model used tools": "The summary couldn't be used because the model used tools."
        default: "This handover option is unavailable."
        }
    }

    static func visibleChoices(_ choices: [AgentModeViewModel.ProviderSwitchChoice]) -> [AgentModeViewModel.ProviderSwitchChoice] {
        choices.filter { !$0.hidden && !($0.mode == .history && $0.unavailable != nil) }
    }

    static func tokenEstimateText(bytes: Int, budget: AgentProviderHandover.Budget) -> String {
        let tokens = Int((AgentProviderHandover.estimate(bytes: bytes) + budget.instructionTokens + budget.inputTokens).rounded(.up))
        return "~\(tokens) tokens"
    }

    var body: some View {
        if let preview = viewModel.providerSwitchPreview {
            VStack(alignment: .leading, spacing: 14) {
                Text("Switch to \(preview.destination.displayName) / \(viewModel.inputBarModelDisplayName(rawModel: preview.model, agentKind: preview.destination))")
                    .font(.headline)
                if preview.updated { Text("Preview updated.").foregroundStyle(.secondary) }
                if preview.building { ProgressView() }
                ForEach(Self.visibleChoices(preview.choices), id: \.mode.rawValue) { choice in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Button {
                                viewModel.selectProviderSwitchChoice(choice.mode, previewID: preview.id)
                                showsPayload = false
                                payload = ""
                            } label: {
                                Label(choice.label, systemImage: preview.selected == choice.mode ? "largecircle.fill.circle" : "circle")
                            }
                            .buttonStyle(.plain)
                            .disabled(choice.unavailable != nil || choice.bytes == 0 || preview.generationItemID != nil)
                            Spacer()
                        }
                        if choice.mode != .history, let reason = choice.unavailable { Text(Self.unavailableText(reason)).foregroundStyle(.secondary) }
                        if choice.bytes > 0, let budget = preview.budget {
                            Text(Self.tokenEstimateText(bytes: choice.bytes, budget: budget))
                        }
                        if let omissions = choice.omissions { Text("Not included: \(omissions)").foregroundStyle(.secondary) }
                    }
                    .padding(8)
                    .background(.quaternary.opacity(preview.selected == choice.mode ? 1 : 0), in: RoundedRectangle(cornerRadius: 6))
                }
                DisclosureGroup("Show handover", isExpanded: $showsPayload) {
                    ScrollView { Text(payload).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(height: 180)
                }
                .disabled(preview.chosen?.bytes ?? 0 == 0)
                .onChange(of: preview.id) {
                    // A same-identity rebuild (streaming drift, refreshed choices) keeps the arm;
                    // a different destination/model/session drops it.
                    if armedPreviewKey != forceKey(preview) { armedPreviewKey = nil }
                }
                .task(id: "\(preview.id)-\(preview.selected?.rawValue ?? "")-\(showsPayload)") {
                    payload = ""
                    if showsPayload, let mode = preview.selected {
                        let rendered = await viewModel.providerSwitchPayload(preview.id, mode: mode)
                        guard !Task.isCancelled, viewModel.providerSwitchPreview?.id == preview.id,
                              viewModel.providerSwitchPreview?.selected == mode else { return }
                        payload = rendered ?? ""
                    }
                }
                let admission = viewModel.providerSwitchPreviewAdmission(preview)
                if case let .forceable(cause) = admission, !preview.isReview {
                    let provider = preview.sourceAgent.displayName
                    // The force buttons carry the same payload-readiness gates as Switch; the
                    // apply guard refuses anything they miss, so keep them aligned.
                    let forceUnavailable = preview.building || preview.selected == nil
                        || preview.chosen?.unavailable != nil || preview.chosen?.bytes ?? 0 == 0
                        || preview.generationItemID != nil || viewModel.providerSwitchMutation != nil
                    VStack(alignment: .leading, spacing: 5) {
                        Text(cause.message(provider: provider)).foregroundStyle(.secondary)
                        if armedPreviewKey == forceKey(preview) {
                            Text("This stops \(provider) mid-turn; whatever it was doing is dropped. The conversation carries over.")
                                .foregroundStyle(.secondary)
                            Button("Stop \(provider) and switch") {
                                armedPreviewKey = nil
                                Task { await viewModel.applyProviderSwitch(preview.id, force: true) }
                            }
                            .disabled(forceUnavailable)
                        } else {
                            Button("Stop \(provider) and switch") { armedPreviewKey = forceKey(preview) }
                                .disabled(forceUnavailable)
                        }
                    }
                } else if let reason = admission.message(provider: preview.sourceAgent.displayName) {
                    Text(Self.blockerText(reason)).foregroundStyle(.secondary)
                }
                if !preview.building, preview.failure == nil, preview.selected == nil {
                    Text(preview.isReview ? "No handover fits. You can cancel or discard it." : "No handover fits. You can cancel.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    if preview.isReview {
                        Button("Discard handover") { Task { await viewModel.applyProviderSwitch(preview.id, discard: true) } }
                            .disabled(viewModel.providerSwitchDiscardBlocker(preview) != nil)
                    }
                    Spacer()
                    Button(viewModel.providerSwitchMutation?.phase == .detached || viewModel.providerSwitchMutation?.phase == .staged ? "Close" : "Cancel") {
                        viewModel.cancelProviderSwitchPreview()
                    }.keyboardShortcut(.cancelAction)
                    Button("Switch") { Task { await viewModel.applyProviderSwitch(preview.id) } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(preview.building || preview.selected == nil || preview.chosen?.unavailable != nil || preview.chosen?.bytes ?? 0 == 0 || preview.generationItemID != nil || viewModel.providerSwitchPreviewBlocker(preview) != nil || viewModel.providerSwitchMutation != nil)
                }
            }
            .padding(20)
            .frame(width: 580)
        }
    }
}
