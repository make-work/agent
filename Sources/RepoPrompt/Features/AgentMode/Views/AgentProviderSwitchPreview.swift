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

/// Broad VM publications may update this leaf, but must not resubmit its composer sibling.
private struct AgentProviderSwitchChrome: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    @ObservedObject var viewModel: AgentModeViewModel
    let tabID: UUID?

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.providerSwitchChrome")
        #endif
        VStack(spacing: 0) {
            if let snapshot = tabID.flatMap({ viewModel.runtimeHost.w25_cachedTabSnapshot(for: $0) }) {
                ClaudeOverflowRecoveryBanner(
                    state: snapshot.claudeOverflow.state,
                    onContinueFresh: { holdID in
                        await viewModel.continueFreshAfterClaudeOverflow(tabID: snapshot.tabID, expectedHoldID: holdID)
                    }
                )
                .id(snapshot.currentRestorationBindingToken)
            }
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
