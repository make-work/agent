import AppKit
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import SwiftUI

/// Sidebar vibrancy wrapper so the Settings search bar area blends with the
/// `List(.sidebar)` material below it instead of dropping onto the default
/// window content background.
private struct SettingsSidebarMaterialView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        view.material = .sidebar
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct SettingsView: View {
    let promptViewModel: PromptViewModel
    let apiSettingsViewModel: APISettingsViewModel
    let windowState: WindowState
    var onAPIKeyUpdated: (() -> Void)?

    @Binding var selectedTab: SettingsTab
    private let showsWizard: Bool
    private let firstLaunch: AgentSetupView.FirstLaunch?
    @State private var searchText: String = ""
    @State private var providerReveal: ProviderReveal?
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    /// Add a closure to handle closing/dismissing this view.
    var closeAction: (() -> Void)?

    static let sidebarSectionOrder = TabSection.allCases

    static func tabs(in section: TabSection) -> [SettingsTab] {
        section.tabs
    }

    static func searchResults(for searchText: String) -> [SettingsTab] {
        SettingsTab.searchResults(for: searchText)
    }

    static func listed(_ tabs: [SettingsTab], showsWizard: Bool) -> [SettingsTab] {
        showsWizard ? tabs : tabs.filter { $0 != .setupWizard }
    }

    init(
        promptViewModel: PromptViewModel,
        apiSettingsViewModel: APISettingsViewModel,
        windowState: WindowState,
        onAPIKeyUpdated: (() -> Void)?,
        selectedTab: Binding<SettingsTab>,
        showsWizard: Bool = true,
        firstLaunch: AgentSetupView.FirstLaunch? = nil,
        closeAction: (() -> Void)? = nil
    ) {
        self.promptViewModel = promptViewModel
        self.apiSettingsViewModel = apiSettingsViewModel
        self.windowState = windowState
        self.onAPIKeyUpdated = onAPIKeyUpdated
        _selectedTab = selectedTab
        self.showsWizard = showsWizard
        self.firstLaunch = firstLaunch
        self.closeAction = closeAction
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left sidebar — native sectioned list, Xcode-like rhythm.
            VStack(spacing: 0) {
                sidebarSearchBox
                    .padding(.horizontal, fontPreset.scaledClamped(8, max: 12))
                    .padding(.top, fontPreset.scaledClamped(8, max: 12))
                    .padding(.bottom, fontPreset.scaledClamped(4, max: 8))
                    .frame(maxWidth: .infinity)
                    .background(SettingsSidebarMaterialView())

                sidebarList
            }
            .frame(
                minWidth: fontPreset.scaledClamped(200, max: 250),
                idealWidth: fontPreset.scaledClamped(215, max: 280),
                maxWidth: fontPreset.scaledClamped(260, max: 330)
            )

            Divider()

            // Right side with content
            VStack(spacing: 0) {
                pagePicker
                SettingsDetailViewport {
                    contentView
                        .id(selectedTab)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: selectedTab.destination == .setupWizard) {
            guard selectedTab.destination != .setupWizard else { return }
            await apiSettingsViewModel.loadStoredDataIfNeeded()
        }
        .onDisappear { apiSettingsViewModel.cancelSettingsLogin() }
        .onChange(of: searchText) { providerReveal = nil }
        .onChange(of: selectedTab) { _, page in
            if providerReveal?.tab != page {
                providerReveal = nil
            }
            if !searchText.isEmpty, !Self.listed(Self.searchResults(for: searchText), showsWizard: showsWizard).contains(page) {
                searchText = ""
            }
        }
    }

    // MARK: - Sidebar (native sectioned list)

    private var sidebarSelection: Binding<SettingsTab?> {
        Binding(
            get: {
                if searchText.isEmpty {
                    return selectedTab.sidebarTab
                }
                // A new provider search can target a different card on the same page.
                if selectedTab == .cliProviders || selectedTab == .apiGeneral, providerReveal?.forPage(selectedTab)?.query != searchText {
                    return nil
                }
                return selectedTab
            },
            set: { tab in
                guard let tab else { return }
                providerReveal = ProviderReveal(tab: tab, query: searchText)
                selectedTab = tab
            }
        )
    }

    @ViewBuilder
    private var sidebarList: some View {
        let searchResults = Self.listed(Self.searchResults(for: searchText), showsWizard: showsWizard)
        if searchText.isEmpty {
            List(selection: sidebarSelection) {
                ForEach(Self.sidebarSectionOrder, id: \.self) { section in
                    Section {
                        ForEach(Self.listed(Self.tabs(in: section), showsWizard: showsWizard), id: \.self) { tab in
                            sidebarRow(for: tab)
                                .tag(Optional(tab))
                        }
                    } header: {
                        Text(section.rawValue)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                            .textCase(.uppercase)
                            .tracking(0.8)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .listStyle(.sidebar)
        } else if searchResults.isEmpty {
            noResultsView
        } else {
            List(selection: sidebarSelection) {
                ForEach(searchResults, id: \.self) { tab in
                    sidebarRow(for: tab)
                        .tag(Optional(tab))
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func sidebarRow(for tab: SettingsTab) -> some View {
        HStack(spacing: fontPreset.scaledClamped(6, max: 9)) {
            Label(searchText.isEmpty ? tab.title : tab.searchTitle, systemImage: tab.iconName)
                .labelStyle(.titleAndIcon)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 13))
                .lineLimit(searchText.isEmpty ? 1 : 3)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .hoverTooltip(tab.searchTitle)
    }

    private var sidebarSearchBox: some View {
        HStack(spacing: fontPreset.scaledClamped(6, max: 9)) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(Color(NSColor.labelColor).opacity(0.6))
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
            TextField("Search Settings", text: $searchText)
                .textFieldStyle(PlainTextFieldStyle())
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundColor(Color(NSColor.labelColor))
                .accessibilityLabel("Search settings")
                .onSubmit {
                    if let first = Self.listed(Self.searchResults(for: searchText), showsWizard: showsWizard).first {
                        sidebarSelection.wrappedValue = first
                    }
                }
                .onKeyPress(.escape) {
                    if !searchText.isEmpty {
                        searchText = ""
                        return .handled
                    }
                    return .ignored
                }
            if !searchText.isEmpty {
                Button(action: { searchText = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("Clear settings search")
            }
        }
        .padding(.horizontal, fontPreset.scaledClamped(7, max: 11))
        .padding(.vertical, fontPreset.scaledClamped(4, max: 7))
        .background(Color.clear)
        .cornerRadius(fontPreset.scaledClamped(14, max: 20))
        .overlay(
            RoundedRectangle(cornerRadius: fontPreset.scaledClamped(14, max: 20))
                .stroke(Color(NSColor.systemGray).opacity(0.75), lineWidth: 0.5)
        )
    }

    private var noResultsView: some View {
        VStack(spacing: fontPreset.scaledClamped(6, max: 10)) {
            Image(systemName: "magnifyingglass")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 20))
                .foregroundColor(.secondary)
            Text("No settings found")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                .foregroundColor(.secondary)
            Text("Try different search terms")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, fontPreset.scaledClamped(28, max: 38))
    }

    @ViewBuilder
    private var pagePicker: some View {
        let pages = selectedTab.pages
        if pages.count > 1 {
            let picker = Picker(selectedTab.sidebarTab.title, selection: Binding(
                get: { selectedTab.destination },
                set: { selectedTab = $0 }
            )) {
                ForEach(pages, id: \.self) { page in
                    Text(page.pageTitle).tag(page)
                }
            }
            ViewThatFits(in: .horizontal) {
                picker.labelsHidden().pickerStyle(.segmented).fixedSize()
                picker.pickerStyle(.menu)
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            Divider()
        }
    }

    @ViewBuilder
    private var contentView: some View {
        switch selectedTab {
        case .appearance:
            AppearanceSettingsView(promptViewModel: promptViewModel)
        case .licenseUpdates:
            LicenseUpdatesSettingsView(
                closeAction: closeAction
            )
        case .mcp:
            MCPSettingsView(
                vm: windowState.mcpServer,
                promptVM: promptViewModel,
                windowID: windowState.windowID,
                onNavigate: { tab in selectedTab = tab },
                closeAction: closeAction
            )
        case .mcpTools:
            MCPToolsSettingsView(server: windowState.mcpServer)
        case .permissions:
            PermissionsSettingsView()
        case .keyboardShortcuts:
            KeyboardShortcutsSettingsView()
        case .advanced, .experimental:
            List(Self.searchResults(for: selectedTab.title), id: \.self) { result in
                Button(result.searchTitle) { selectedTab = result }
            }
        case .chats:
            ChatSettingsView()
        case .filesAndFolders:
            ScrollView { FilesAndFoldersSettingsView().padding() }
        case .workspaceLinks:
            ScrollView { WorkspaceLinksSettingsView().padding() }
        case .packaging:
            ScrollView { PromptPackagingSettingsView(promptViewModel: promptViewModel).padding() }
        case .projectHooks:
            WorkspaceSettingsContent { workspace in
                ScrollView { ProjectHooksSettingsView(workspaceID: workspace?.id).padding() }
            }
        case .environment:
            ScrollView { ProviderEnvironmentFilteringSettingsView(settings: .shared).padding() }
        case .remote:
            if let runtimeHost = SettingsProviderRuntimeAccess.current {
                RemoteSettingsView(
                    gateway: runtimeHost.remoteGatewayController,
                    onAppearConfigure: {
                        runtimeHost.configureRemoteGateway()
                    }
                )
            }
        case .notifications:
            NotificationSettingsView()
        case .apiGeneral:
            APISettingsView(
                viewModel: apiSettingsViewModel,
                onAPIKeyUpdated: onAPIKeyUpdated,
                revealProvider: providerReveal?.forPage(selectedTab)
            )
        case .openRouter:
            OpenRouterSettingsView(viewModel: apiSettingsViewModel)
                .padding(.top)
        case .customProvider:
            CustomProviderSettingsView(viewModel: apiSettingsViewModel)
                .padding(.top)
        case .modelOverrides:
            ModelOverridesSettingsView(apiSettingsViewModel: apiSettingsViewModel)
        case .cliProviders:
            CLIProvidersSettingsView(
                viewModel: apiSettingsViewModel,
                promptViewModel: promptViewModel,
                windowID: windowState.windowID,
                providerPermissionsViewModel: { makeAgentProviderPermissionsSettingsViewModel() },
                onAPIKeyUpdated: onAPIKeyUpdated,
                onNavigate: { tab in selectedTab = tab },
                revealProvider: providerReveal?.forPage(selectedTab)
            )
        case .promptOrder:
            ScrollView {
                PromptOrderSettingsView(promptViewModel: promptViewModel)
            }
        case .manageWorkspaces:
            ManageWorkspacesView(isPresented: .constant(true), showCloseButton: false)
                .environmentObject(windowState.workspaceManager)
        case .managePresets:
            WorkspaceSettingsContent { workspace in
                if let activeWorkspace = workspace {
                    ManagePresetsView(
                        isPresented: .constant(true),
                        showCloseButton: false,
                        workspace: activeWorkspace
                    )
                    .id(activeWorkspace.id)
                } else {
                    VStack {
                        Text("No Active Workspace")
                            .font(.headline)
                        Text("Open a workspace to manage its file presets.")
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        case .modelPresets:
            ModelPresetsSettingsView(promptViewModel: promptViewModel)
        case .workflowPresets:
            WorkflowPresetsSettingsView(promptViewModel: promptViewModel)
        case .copyPresets:
            // Legacy deep-link target: render the unified Workflow Presets
            // surface with the Copy scope preselected.
            WorkflowPresetsSettingsView(promptViewModel: promptViewModel, initialScope: .copy)
        case .chatPresets:
            // Legacy deep-link target: render the unified Workflow Presets
            // surface with the Chat scope preselected.
            WorkflowPresetsSettingsView(promptViewModel: promptViewModel, initialScope: .chat)
        case .contextBuilder:
            ContextBuilderSettingsView(
                contextBuilderVM: windowState.contextBuilderAgentViewModel,
                promptVM: promptViewModel,
                apiSettingsVM: apiSettingsViewModel,
                windowID: windowState.windowID,
                onNavigate: { tab in selectedTab = tab }
            )
        case .automaticWakes:
            AutomaticWakesSettingsView()
        case .operatorPresence:
            OperatorPresenceSettingsView()
        case .agentsMap:
            VStack(spacing: 0) {
                AgentsMapSettingsView()
                Divider()
                FeatureSwitch(feature: .agentsMapLiveState)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        case .setupWizard, .agentMode:
            AgentSetupView(
                apiSettingsVM: apiSettingsViewModel,
                firstLaunch: firstLaunch,
                openProject: {
                    try await windowState.openSettingsProject(routing: WindowState.sharedMCPWindowRouting) {
                        await SettingsWindowCoordinator.shared.pickProject(for: windowState)
                    }
                },
                onNavigate: { tab in selectedTab = tab }
            )
        case .agentModels:
            WorkspaceSettingsContent { workspace in
                AgentModelsSettingsView(
                    promptVM: promptViewModel,
                    apiSettingsVM: apiSettingsViewModel,
                    windowID: windowState.windowID,
                    workspaceID: workspace?.id,
                    workspaceName: workspace?.name,
                    settingsManager: windowState.settingsManager,
                    onNavigate: { tab in selectedTab = tab }
                )
            }
        case .agentPermissions:
            let shellVMs = makeAgentPermissionsShellViewModels()
            AgentPermissionsSettingsView(
                apiSettingsVM: apiSettingsViewModel,
                providerViewModel: shellVMs.provider,
                subagentViewModel: shellVMs.subagent,
                diagnosticsViewModel: shellVMs.diagnostics,
                onNavigate: { tab in selectedTab = tab }
            )
        case .agentWorkflows:
            AgentModeWorkflowsSettingsView(
                workflowStore: .shared,
                onNavigate: { tab in selectedTab = tab }
            )
        }
    }

    /// Builds a provider-permissions VM wired to this window's Agent Mode binding
    /// service. Both CLI Providers and Agent Permissions use this path so provider-native
    /// mutations refresh active sessions consistently.
    ///
    /// SEARCH-HELPER: Agent Provider Permissions VM, CLI Providers inline permissions,
    /// Direct Agents scope VM, shared storage diagnostics
    @MainActor
    private func makeAgentProviderPermissionsSettingsViewModel() -> AgentProviderPermissionsSettingsViewModel {
        let agentModeVM = windowState.agentModeViewModel
        let bindingService = agentModeVM.providerBindingService
        let securePermissions = bindingService.preferences.securePermissions
            ?? AgentPermissionSecureStore.shared
        let diagnostics = AgentPermissionStorageDiagnosticsViewModel(
            securePermissions: securePermissions
        )
        return AgentProviderPermissionsSettingsViewModel(
            bindingService: bindingService,
            securePermissions: securePermissions,
            diagnostics: diagnostics,
            onProviderPreferenceChanged: { [weak agentModeVM] providerID in
                guard let agentModeVM,
                      providerID != .antigravity || agentModeVM.providerBindingService.preferences.securePermissions == nil else { return }
                agentModeVM.providerPreferenceDidChange(providerID, bumpProviderBindingRevision: false)
            },
            claudeEffortLevelProvider: { [weak agentModeVM] in
                guard let agentModeVM,
                      let tabID = agentModeVM.currentTabID,
                      let snapshot = agentModeVM.composerSessionSnapshot(for: tabID),
                      snapshot.selectedAgent.usesClaudeTooling else { return nil }
                return snapshot.claudeEffortLevel
            },
            // Settings and the composer edit the same active conversation's effort.
            onClaudeEffortLevelChanged: { [weak agentModeVM] level in
                agentModeVM?.setClaudeEffortLevel(level)
            }
        )
    }

    /// Builds the focused view models used by `AgentPermissionsSettingsView`'s
    /// scope shell. The provider VM uses the same wiring as CLI Providers, and the
    /// sub-agent VM shares its secure store and diagnostics banner.
    ///
    /// SEARCH-HELPER: Agent Permissions shell view models, focused VMs, Direct Agents
    /// scope VM, Sub-Agents scope VM, shared storage diagnostics
    @MainActor
    private func makeAgentPermissionsShellViewModels() -> (
        provider: AgentProviderPermissionsSettingsViewModel,
        subagent: AgentSubagentPermissionsSettingsViewModel,
        diagnostics: AgentPermissionStorageDiagnosticsViewModel
    ) {
        let provider = makeAgentProviderPermissionsSettingsViewModel()
        let securePermissions = provider.securePermissions ?? AgentPermissionSecureStore.shared
        let diagnostics = provider.diagnostics
        let subagent = AgentSubagentPermissionsSettingsViewModel(
            securePermissions: securePermissions,
            diagnostics: diagnostics
        )
        return (provider, subagent, diagnostics)
    }
}

struct SettingsDetailViewport<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        GeometryReader { geometry in
            content
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .clipped()
    }
}

/// Only workspace-scoped panes need to follow a switch in the target window.
private struct WorkspaceSettingsContent<Content: View>: View {
    @EnvironmentObject private var manager: WorkspaceManagerViewModel
    @ViewBuilder let content: (WorkspaceModel?) -> Content

    var body: some View {
        content(manager.activeWorkspace)
    }
}
