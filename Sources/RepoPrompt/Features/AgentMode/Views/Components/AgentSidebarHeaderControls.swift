import RepoPromptDesignSystem
import SwiftUI

// Filter tabs and search field above the session list.
//
// Tabs choose the dataset and search narrows it, so search sits directly above the results it
// filters. The tab track, the search field and the row backgrounds share one gutter, so they have
// identical edges. Section headers, the search text and row titles share a second, inner inset.
// Spacing is tighter inside the header than between the header and the list.
//
// SEARCH-HELPER: sidebar header, sidebar search, sidebar tabs, collapse all threads.

/// The sidebar's layout grid, shared by the header, section headers and rows so they cannot drift.
/// Holds resolved values only: the preset-aware initializer lives next to the call site in
/// `AgentSessionsSidebarView`, so this file stays free of App-layer font references.
struct AgentSidebarMetrics {
    /// The status plate leading each row. Section header chevrons and the search icon use this slot
    /// too, so all of them line up in one column.
    static let statusPlateSize: CGFloat = 16

    /// The shared gutter: sidebar edge to the tab track, search field and row backgrounds.
    var gutter: CGFloat
    /// Row background edge to its content.
    var rowHorizontalPadding: CGFloat
    /// Between a row's status plate and its title.
    var rowSpacing: CGFloat
    /// Above the first section header in the list.
    var firstSectionHeaderTopPadding: CGFloat
    /// Matches the rows' minimum height.
    var searchHeight: CGFloat
    var trackHeight: CGFloat
    /// Gap between the track and its selected pill. Both are capsules, so the pill's radius is
    /// always the track's radius minus this inset.
    var trackInset: CGFloat
    /// Tabs to search.
    var controlSpacing: CGFloat
    /// The split view already accounts for toolbar chrome. Inset the track inside the sidebar.
    var topInset: CGFloat
    /// Search to the first section header, as seen.
    var searchToFirstHeaderGap: CGFloat
    var searchIconSize: CGFloat
    var searchFont: Font
    var tabFont: Font

    /// Row background edge to row title text, measured inside the gutter. Section headers use it too.
    var rowTextInset: CGFloat {
        rowHorizontalPadding + Self.statusPlateSize + rowSpacing
    }

    var segmentHeight: CGFloat {
        trackHeight - trackInset * 2
    }

    /// The first section header's own top padding counts toward the gap.
    var bottomInset: CGFloat {
        searchToFirstHeaderGap - firstSectionHeaderTopPadding
    }
}

// MARK: - Search

struct AgentSidebarSearchField: View {
    @Binding var text: String
    let placeholder: String
    let metrics: AgentSidebarMetrics

    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: metrics.rowSpacing) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: metrics.searchIconSize, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: AgentSidebarMetrics.statusPlateSize)
                .accessibilityHidden(true)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(metrics.searchFont)
                .focused($isFocused)
                .onKeyPress(.escape) {
                    guard !text.isEmpty else { return .ignored }
                    text = ""
                    return .handled
                }

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: metrics.searchIconSize))
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, metrics.rowHorizontalPadding)
        .frame(height: metrics.searchHeight)
        .background(
            Capsule(style: .continuous)
                .fill(Color(NSColor.labelColor).opacity(0.05))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.accentColor.opacity(isFocused ? 0.7 : 0), lineWidth: 1)
        )
        .contentShape(Capsule(style: .continuous))
        .onTapGesture { isFocused = true }
        .animation(.easeOut(duration: 0.12), value: isFocused)
    }
}

// MARK: - Tabs

struct AgentSidebarTabStrip: View {
    let selection: AgentSidebarTab
    let metrics: AgentSidebarMetrics
    let onSelect: (AgentSidebarTab) -> Void

    @Namespace private var selectionNamespace

    var body: some View {
        let tabs = AgentSidebarTab.allCases
        AgentSidebarTabTrackLayout {
            ForEach(Array(tabs.enumerated()), id: \.element) { index, tab in
                AgentSidebarTabButton(
                    tab: tab,
                    isSelected: tab == selection,
                    // No divider touches the selected pill.
                    showsLeadingDivider: index > 0 && tab != selection && tabs[index - 1] != selection,
                    selectionNamespace: selectionNamespace,
                    metrics: metrics,
                    action: { onSelect(tab) }
                )
            }
        }
        .padding(metrics.trackInset)
        .frame(height: metrics.trackHeight)
        .background(Capsule(style: .continuous).fill(Color(NSColor.labelColor).opacity(0.05)))
        // Scoped to the strip: only the selection pill animates, never the list it filters.
        .animation(.easeInOut(duration: 0.15), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Show sessions")
    }
}

/// Fills the track while sizing segments to their labels: each segment gets its label's width plus
/// an equal share of what is left, so short labels do not float and long ones are not cramped.
private struct AgentSidebarTabTrackLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(
            width: proposal.width ?? sizes.reduce(0) { $0 + $1.width },
            height: sizes.map(\.height).max() ?? 0
        )
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        guard !subviews.isEmpty else { return }
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let share = (bounds.width - widths.reduce(0, +)) / CGFloat(subviews.count)
        var x = bounds.minX
        for (subview, width) in zip(subviews, widths) {
            let segmentWidth = max(0, width + share)
            subview.place(
                at: CGPoint(x: x, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: segmentWidth, height: bounds.height)
            )
            x += segmentWidth
        }
    }
}

private struct AgentSidebarTabButton: View {
    let tab: AgentSidebarTab
    let isSelected: Bool
    let showsLeadingDivider: Bool
    let selectionNamespace: Namespace.ID
    let metrics: AgentSidebarMetrics
    let action: () -> Void

    @State private var isHovered = false

    private var foreground: Color {
        if isSelected || isHovered {
            return Color(NSColor.labelColor)
        }
        return Color(NSColor.secondaryLabelColor)
    }

    var body: some View {
        Button(action: action) {
            // One weight in every state, so selecting a tab never shifts its neighbours.
            Text(tab.title)
                .font(metrics.tabFont)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(foreground)
                .padding(.horizontal, metrics.rowHorizontalPadding)
                .frame(maxWidth: .infinity)
                .frame(height: metrics.segmentHeight)
                .background {
                    if isSelected {
                        Capsule(style: .continuous)
                            .fill(Color(NSColor.labelColor).opacity(0.14))
                            .matchedGeometryEffect(id: "selection", in: selectionNamespace)
                    }
                }
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color(NSColor.labelColor).opacity(showsLeadingDivider ? 0.12 : 0))
                .frame(width: 1, height: metrics.segmentHeight / 2)
                .allowsHitTesting(false)
        }
        .onHover { isHovered = $0 }
        .hoverTooltip(tab.helpText, .bottom)
        .accessibilityLabel(tab.title)
        .accessibilityHint(tab.helpText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Collapse

/// Owns the sidebar's titlebar items. Evaluating this content again can make SwiftUI remake the AppKit
/// toolbar items, so equality keeps sidebar updates out and each button follows its own state.
struct AgentSidebarTitlebarToolbar: View, Equatable {
    let agentModeVM: AgentModeViewModel
    let sidebarUI: AgentSessionSidebarUIStore
    let promptManager: PromptViewModel
    /// Not compared: it only reaches objects that live as long as the sidebar.
    let onNewSession: () -> Void

    static func == (lhs: AgentSidebarTitlebarToolbar, rhs: AgentSidebarTitlebarToolbar) -> Bool {
        lhs.agentModeVM === rhs.agentModeVM
            && lhs.sidebarUI === rhs.sidebarUI
            && lhs.promptManager === rhs.promptManager
    }

    var body: some View {
        #if DEBUG
            let _ = AgentSidebarRowRenderProbe.onTitlebarToolbarBody?()
        #endif
        Color.clear.toolbar { titlebarActions }
    }

    @ToolbarContentBuilder
    private var titlebarActions: some ToolbarContent {
        if #available(macOS 26.0, *) {
            titlebarActionsGroup.sharedBackgroundVisibility(.hidden)
        } else {
            titlebarActionsGroup
        }
    }

    @ToolbarContentBuilder
    private var titlebarActionsGroup: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            AgentSidebarCollapseAllControl(agentModeVM: agentModeVM, sidebarUI: sidebarUI, promptManager: promptManager)
            AgentModeTitlebarNewSessionButton(action: onNewSession)
        }
    }
}

/// Follows the sidebar state the collapse button shows; the button redraws only when that changes.
struct AgentSidebarCollapseAllControl: View {
    let agentModeVM: AgentModeViewModel
    @ObservedObject var sidebarUI: AgentSessionSidebarUIStore
    /// Not observed: it changes with typing and file selections, which the button never shows.
    let promptManager: PromptViewModel
    @State private var tabSignatures: [AgentModeViewModel.AgentSessionSidebarTabMetadataSignature] = []
    @State private var activeTabID: UUID?
    /// The live links last seen on the Overseers tab, the only tab that groups by them.
    @State private var liveRelations: Set<AgentSidebarOverseerRelation> = []

    var body: some View {
        // Reading these lets a change to a tab, the active tab or a link update the button.
        let _ = (tabSignatures, activeTabID, liveRelations)
        let searchText = sidebarUI.snapshot.searchText
        AgentSidebarCollapseAllButton(
            state: collapseAllState(diagnosticSource: "collapseAllButton.body"),
            tab: sidebarUI.snapshot.sidebarTab,
            isSearching: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            action: toggleAllThreads
        )
        .equatable()
        .onChange(of: sidebarUI.snapshot.sidebarTab, initial: true) { refreshLiveRelations() }
        .onReceive(promptManager.$currentComposeTabs) { tabs in
            let signatures = agentModeVM.makeSessionSidebarTabMetadataSignatures(for: tabs)
            if signatures != tabSignatures { tabSignatures = signatures }
        }
        .onReceive(promptManager.$activeComposeTabID) { activeTabID = $0 }
        .onReceive(
            NotificationCenter.default.publisher(for: .agentSessionLinkOverseerProjectionDidChange, object: agentModeVM)
                .receive(on: DispatchQueue.main)
        ) { _ in
            refreshLiveRelations()
        }
    }

    private func refreshLiveRelations() {
        guard sidebarUI.snapshot.sidebarTab == .overseers else { return }
        let relations = agentModeVM.sidebarLiveOverseerRelations()
        if relations != liveRelations { liveRelations = relations }
    }

    private func collapseAllState(diagnosticSource: String) -> AgentModeViewModel.SidebarCollapseAllState {
        agentModeVM.sidebarCollapseAllState(
            for: promptManager.currentComposeTabs,
            currentTabID: promptManager.activeComposeTabID,
            searchText: sidebarUI.snapshot.searchText,
            diagnosticSource: diagnosticSource
        )
    }

    private func toggleAllThreads() {
        // A thread that just became foldable may still be waiting to be compared.
        agentModeVM.ui.screenUpdates.finish(.sidebarRows)
        let tabs = promptManager.currentComposeTabs
        let currentTabID = promptManager.activeComposeTabID
        withAnimation(.easeInOut(duration: 0.15)) {
            switch collapseAllState(diagnosticSource: "collapseAllButton.action") {
            case .canCollapse:
                agentModeVM.collapseAllSidebarThreads(for: tabs, currentTabID: currentTabID)
            case .canExpand:
                agentModeVM.expandAllSidebarThreads(for: tabs, currentTabID: currentTabID)
            case .unavailable:
                break
            }
        }
    }
}

/// Collapse or expand every group in the selected tab. Lives in the titlebar because it controls the
/// list, not search. When nothing can fold it dims rather than disappears, so the titlebar cluster
/// never reflows and the reason is one hover away.
struct AgentSidebarCollapseAllButton: View, Equatable {
    let state: AgentModeViewModel.SidebarCollapseAllState
    let tab: AgentSidebarTab
    let isSearching: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var clickTick = 0

    /// `action` is not compared: it reads the current state when clicked.
    static func == (lhs: AgentSidebarCollapseAllButton, rhs: AgentSidebarCollapseAllButton) -> Bool {
        lhs.state == rhs.state && lhs.tab == rhs.tab && lhs.isSearching == rhs.isSearching
    }

    private var isAvailable: Bool {
        state != .unavailable
    }

    private var tooltip: String {
        switch state {
        case .canCollapse:
            "Collapse all \(tab.collapsibleNoun)"
        case .canExpand:
            "Expand all \(tab.collapsibleNoun)"
        case .unavailable:
            isSearching ? "Clear search to collapse \(tab.collapsibleNoun)" : "No \(tab.collapsibleNoun) to collapse here"
        }
    }

    var body: some View {
        #if DEBUG
            let _ = AgentSidebarRowRenderProbe.onCollapseAllButtonBody?(tab, state)
        #endif
        Button {
            clickTick &+= 1
            action()
        } label: {
            Image(systemName: state == .canExpand ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(.primary.opacity(!isAvailable ? 0.3 : isHovered ? 1.0 : 0.7))
                .contentTransition(.symbolEffect(.replace.downUp))
                .symbolEffect(.bounce.down, value: clickTick)
        }
        .buttonStyle(TitlebarAccessoryButtonStyle(isHovering: isHovered && isAvailable))
        .disabled(!isAvailable)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .hoverTooltip(tooltip, .bottom)
        .accessibilityLabel(tooltip)
        .animation(.easeInOut(duration: 0.15), value: state)
    }
}
