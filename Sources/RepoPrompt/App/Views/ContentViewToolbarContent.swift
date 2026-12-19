import RepoPromptDesignSystem
import SwiftUI

// MARK: - Content View Toolbar Content

struct ContentViewToolbarContent: ToolbarContent {
    let windowState: WindowState
    let recommendationWizardViewModel: RecommendationWizardViewModel?
    @Binding var showRecommendationsPopover: Bool
    @Binding var showMCPServerPopover: Bool

    #if DEBUG
        static var omitToolbarForTesting = false
    #endif

    var body: some ToolbarContent {
        #if DEBUG
            if !Self.omitToolbarForTesting { items }
        #else
            items
        #endif
    }

    @ToolbarContentBuilder
    private var items: some ToolbarContent {
        if #available(macOS 26.0, *) {
            agentChatTitleItem
                .sharedBackgroundVisibility(.hidden)
        } else {
            agentChatTitleItem
        }

        #if DEBUG
            if #available(macOS 26.0, *) {
                debugBuildBadgeItem
                    .sharedBackgroundVisibility(.hidden)
            } else {
                debugBuildBadgeItem
            }
        #endif

        // Recommendation wizard button
        ToolbarItem(placement: .automatic) {
            if let wizardVM = recommendationWizardViewModel {
                RecommendationToolbarButtonView(
                    viewModel: wizardVM,
                    showPopover: $showRecommendationsPopover
                )
            }
        }

        // TOOLBAR POPOVER FIX: Pass bindings to prevent state loss during toolbar re-evaluation
        ToolbarItem(placement: .automatic) {
            MCPServerToggleView(windowState: windowState, showPopover: $showMCPServerPopover)
        }

        // Update pill (user-initiated Sparkle UI)
        ToolbarItem(placement: .automatic) {
            #if DEBUG
                // A hosted test has no app delegate to install the updater.
                if let manager = SparkleUpdaterManager.shared {
                    UpdateAvailableToolbarPill(sparkleManager: manager)
                }
            #else
                UpdateAvailableToolbarPill(sparkleManager: SparkleUpdaterManager.shared)
            #endif
        }
    }

    #if DEBUG
        @ToolbarContentBuilder
        private var debugBuildBadgeItem: some ToolbarContent {
            ToolbarItem(placement: .navigation) {
                DebugBuildToolbarBadge()
            }
        }
    #endif

    @ToolbarContentBuilder
    private var agentChatTitleItem: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            AgentChatTitleClusterView(
                model: windowState.agentChatTitleCluster,
                workspaceAccent: windowState.workspaceAccent,
                menuSnapshot: { [weak windowState] in
                    windowState?.agentChatTitleClusterMenuSnapshot()
                },
                menuActions: windowState.agentChatTitleClusterMenuActions()
            )
        }
    }
}
