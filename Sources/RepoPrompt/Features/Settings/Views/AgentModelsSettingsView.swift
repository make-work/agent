import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptSettingsCore

//
//  AgentModelsSettingsView.swift
//  RepoPrompt
//
//  Unified Agent Models settings page (Extension B, phases 1–3 of the 2026-04-17
//  Settings UI plan). This is the single home for every agent-mode model choice:
//  Oracle, Built-in Chat, Context Builder agent, and MCP agent role defaults.
//
//  SEARCH-HELPER: Agent Models, Oracle Model, Built-in Chat Model,
//  Context Builder Agent, Sub-Agent Role Defaults, Agent Role Defaults,
//  Planning Model, MCP Model Presets
//
//  Related:
//  - VM:            /RepoPrompt/ViewModels/AgentModeUI/AgentModelsSettingsViewModel.swift
//  - Role defaults: /RepoPrompt/Services/MCP/Agent/MCPAgentRoleDefaultsService.swift
//  - Oracle picker: /RepoPrompt/Views/Settings/AIModelDropDown.swift
//

import SwiftUI

/// Single source of truth for agent-mode model configuration: Oracle model,
/// Context Builder agent, MCP role defaults, and the Built-in Chat model
/// override.
struct AgentModelsSettingsView: View {
    @ObservedObject var promptVM: PromptViewModel
    @ObservedObject var apiSettingsVM: APISettingsViewModel
    let windowID: Int
    let workspaceID: UUID?
    let workspaceName: String?
    var onNavigate: ((SettingsTab) -> Void)?

    @StateObject private var viewModel: AgentModelsSettingsViewModel
    @State private var guidanceDraft: (text: String, baseline: String?)?
    @State private var guidanceConflict = false
    @State private var showSettingsPopover: Bool = false
    @State private var showCopyWorkspaceToGlobalConfirmation: Bool = false

    init(
        promptVM: PromptViewModel,
        apiSettingsVM: APISettingsViewModel,
        windowID: Int,
        workspaceID: UUID? = nil,
        workspaceName: String? = nil,
        settingsManager: (any SettingsManaging)? = nil,
        onNavigate: ((SettingsTab) -> Void)? = nil,
        viewModel: AgentModelsSettingsViewModel? = nil
    ) {
        self.promptVM = promptVM
        self.apiSettingsVM = apiSettingsVM
        self.windowID = windowID
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.onNavigate = onNavigate
        _viewModel = StateObject(wrappedValue: viewModel ?? AgentModelsSettingsViewModel(
            apiSettingsVM: apiSettingsVM,
            workspaceID: workspaceID,
            workspaceName: workspaceName,
            settingsManager: settingsManager
        ))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                scopeRoutingSection
                guidanceSection
                roleDefaultsSection
                contextBuilderSection
                oracleSection
                settingsCard {
                    syncToggleRow
                    if !viewModel.syncChatWithOracle {
                        builtinChatRow
                    }
                }
                relatedSettingsSection
                if viewModel.hasWorkspace {
                    scopeCopySettingsFooter
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .onAppear {
            viewModel.updateWorkspaceContext(workspaceID: workspaceID, workspaceName: workspaceName)
        }
        .onChange(of: viewModel.editingScope) { _, _ in
            guidanceDraft = nil
            guidanceConflict = false
        }
        .onChange(of: workspaceID) { _, newWorkspaceID in
            viewModel.updateWorkspaceContext(workspaceID: newWorkspaceID, workspaceName: workspaceName)
        }
        .onChange(of: workspaceName) { _, newWorkspaceName in
            viewModel.updateWorkspaceContext(workspaceID: workspaceID, workspaceName: newWorkspaceName)
        }
        .confirmationDialog(
            "Copy workspace settings to global?",
            isPresented: $showCopyWorkspaceToGlobalConfirmation,
            titleVisibility: .visible
        ) {
            Button("Copy to Global", role: .destructive) {
                viewModel.copyWorkspaceSettingsToGlobal()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces the shared models and guidance for every workspace using global settings.")
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "brain")
                    .font(.title2)
                    .foregroundColor(.accentColor)
                Text("Default Models")
                    .font(.title2).bold()
            }
            Text("For new tasks. Existing conversations keep their models.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                scopeChip(
                    label: viewModel.effectiveScopeDescription,
                    systemImage: viewModel.isEditingWorkspaceSettings ? "rectangle.stack.badge.person.crop" : "globe"
                )
                if let workspaceName = viewModel.workspaceDisplayName {
                    scopeChip(label: "Workspace: \(workspaceName)", systemImage: "rectangle.stack")
                }
            }
        }
    }

    private func scopeChip(label: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2)
            Text(label)
                .font(.caption)
        }
        .foregroundColor(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(4)
    }

    // MARK: - Scope routing

    private var scopeRoutingSection: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(viewModel.workspaceAgentModelsTitle)
                        .font(.headline)
                    Spacer(minLength: 0)
                }

                if viewModel.hasWorkspace {
                    Picker("Default Models scope", selection: Binding(
                        get: { viewModel.inheritanceMode },
                        set: { viewModel.setInheritanceMode($0) }
                    )) {
                        Text("Use global settings").tag(AgentModelsInheritanceMode.useGlobalSettings)
                        Text("Use workspace overrides").tag(AgentModelsInheritanceMode.useWorkspaceOverrides)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("Default Models scope")

                    Text(scopeRoutingExplanation)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .foregroundColor(.secondary)
                        Text(viewModel.noWorkspaceExplanation)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .background(Color.primary.opacity(0.03))
                    .cornerRadius(6)
                }
            }
        }
    }

    private var scopeRoutingExplanation: String {
        switch viewModel.inheritanceMode {
        case .useGlobalSettings:
            "Edits below change the shared models and guidance."
        case .useWorkspaceOverrides:
            "This workspace uses its own complete profile, including guidance."
        }
    }

    private var scopeCopySettingsFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
                .padding(.top, 2)

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(scopeCopySettingsTitle)
                        .font(.callout).bold()
                    Text(scopeCopySettingsDescription)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Button(scopeCopySettingsButtonTitle) {
                    if viewModel.isEditingWorkspaceSettings {
                        showCopyWorkspaceToGlobalConfirmation = true
                    } else {
                        viewModel.copyGlobalSettingsToWorkspaceOverrides()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var scopeCopySettingsTitle: String {
        viewModel.isEditingWorkspaceSettings
            ? "Copy workspace settings to global"
            : "Copy global settings to workspace"
    }

    private var scopeCopySettingsDescription: String {
        viewModel.isEditingWorkspaceSettings
            ? "Replace shared models and guidance with this workspace’s profile."
            : "Replace this workspace’s models and guidance with the shared profile and enable overrides."
    }

    private var scopeCopySettingsButtonTitle: String {
        viewModel.isEditingWorkspaceSettings ? "Copy to Global" : "Copy to Workspace"
    }

    private var guidanceSection: some View {
        let saved = viewModel.profileSnapshot.modelGuidance
        let scope = viewModel.editingScope
        return settingsCard {
            sectionHeader(title: "Model guidance", subtitle: "For agents choosing helpers. Your explicit choice wins. Don’t include secrets.")
            TextField("Model guidance", text: Binding(
                get: { guidanceDraft?.text ?? saved ?? AgentModelsSettingsProfile.starterGuidance },
                set: { guidanceDraft = ($0, guidanceDraft == nil ? saved : guidanceDraft?.baseline) }
            ), axis: .vertical)
                .lineLimit(2 ... 5)
            HStack {
                if guidanceConflict {
                    Text("Settings changed. Discard and try again.").foregroundStyle(.orange)
                }
                Spacer()
                if guidanceDraft != nil {
                    Button("Discard") {
                        guidanceDraft = nil
                        guidanceConflict = false
                    }
                }
                Button("Use starter") { guidanceDraft = (AgentModelsSettingsProfile.starterGuidance, saved) }
                Button("Save") {
                    guard let draft = guidanceDraft else { return }
                    guidanceConflict = !viewModel.saveModelGuidance(draft.text, scope: scope, baseline: draft.baseline)
                    if !guidanceConflict {
                        guidanceDraft = nil
                    }
                }
                .disabled(guidanceDraft == nil || guidanceConflict)
            }
            .controlSize(.small)
        }
    }

    // MARK: - Oracle Row

    private var oracleSection: some View {
        settingsCard {
            sectionHeader(
                title: "Oracle Models",
                subtitle: "Choose a primary Oracle and up to four additional models. Grouped requests run each model independently and keep results separate in roster order."
            )

            VStack(alignment: .leading, spacing: 12) {
                ForEach(0 ..< viewModel.oracleCount, id: \.self) { index in
                    oracleRow(at: index)
                }

                Button {
                    viewModel.addOracle()
                } label: {
                    Label("Add Oracle", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!viewModel.canAddOracle)
                .hoverTooltip(
                    viewModel.canAddOracle
                        ? "Add another Oracle model."
                        : "Choose an Oracle first, or remove an Oracle to stay within the five-model limit."
                )

                Divider()
                oracleReconciliationGuidanceEditor
            }
        }
    }

    private var oracleReconciliationGuidanceEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Reconciliation guidance")
                .font(.callout.weight(.medium))
            Text("Used when two or more Oracle answers are returned to the calling agent. The agent reconciles them; no extra synthesis model runs. Changes affect future requests. Blank text restores the default; the lane manifest and end marker remain fixed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $viewModel.oracleReconciliationGuidanceDraft)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(height: 160)
                .padding(6)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                }
                .accessibilityLabel("Oracle reconciliation guidance")

            HStack {
                Button("Save") { viewModel.saveOracleReconciliationGuidanceDraft() }
                    .disabled(viewModel.oracleGuidanceHasConflict || !viewModel.isOracleGuidanceDraftDirty)
                    .accessibilityLabel("Save Oracle reconciliation guidance")
                Button("Restore Default") { viewModel.restoreDefaultOracleReconciliationGuidance() }
                    .disabled(viewModel.oracleGuidanceHasConflict || (
                        !viewModel.isOracleGuidanceDraftDirty && viewModel.profileSnapshot.oracleReconciliationGuidance == nil
                    ))
                    .accessibilityLabel("Restore default Oracle reconciliation guidance")
                if viewModel.oracleGuidanceHasConflict {
                    Button("Reload Current Text") { viewModel.reloadOracleReconciliationGuidanceDraft() }
                        .accessibilityLabel("Reload Oracle reconciliation guidance")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if viewModel.oracleGuidanceHasConflict {
                Text("Settings or scope changed while you were editing. Reload the current text before saving; this discards your draft.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func oracleRow(at index: Int) -> some View {
        let destination = index == 0
            ? viewModel.oracleModelDestination
            : viewModel.additionalOracleModelDestination(at: index - 1)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                Text(viewModel.oracleLabel(at: index))
                    .font(.callout.weight(.medium))
                    .frame(width: 112, alignment: .leading)

                AIModelDropdown(
                    promptViewModel: promptVM,
                    showSettingsPopover: $showSettingsPopover,
                    windowID: windowID,
                    useBorderlessStyle: false,
                    isInGeneralSettings: true,
                    destination: destination,
                    usesOracleEligibility: true
                )

                Spacer(minLength: 0)

                if index > 0 {
                    Button(role: .destructive) {
                        viewModel.removeOracle(at: index - 1)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .hoverTooltip("Remove \(viewModel.oracleLabel(at: index))")
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "cpu")
                    .foregroundColor(.secondary)
                    .font(.caption)
                Text("Using: \(viewModel.oracleModelName(at: index))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.leading, 124)

            let resolution = PromptViewModel.mcpOraclePlanningModelResolution(
                rawValue: destination.currentRawValue,
                isModelAvailable: { promptVM.mcpOracleIsProviderConfigured(for: $0) }
            )
            switch resolution {
            case .configured, .unconfigured:
                EmptyView()
            case .invalid, .unavailable:
                if let reason = PromptViewModel.mcpOraclePlanningModelErrorMessage(for: resolution) {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.leading, 124)
                }
            }
        }
    }

    // MARK: - Context Builder Row

    private var contextBuilderSection: some View {
        settingsCard {
            sectionHeader(title: "Context Builder", subtitle: "Copy Explorer’s choice once. Future edits, tools and budgets stay separate.")
            if let explore = viewModel.transferableExplore {
                let scope = viewModel.editingScope
                Button("Set both to Explorer’s \(explore.effectiveDisplayName)") {
                    viewModel.useExploreForBoth(explore, scope: scope)
                }.controlSize(.small)
            }

            if let warning = viewModel.contextBuilderSavedSelectionWarning {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if !viewModel.hasConnectedCLIProvider {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundColor(.secondary)
                    Text("Connect a CLI agent to configure Context Builder.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer(minLength: 0)
                    Button {
                        onNavigate?(.cliProviders)
                    } label: {
                        Label("Connect in CLI Providers", systemImage: "terminal")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color.primary.opacity(0.03))
                .cornerRadius(6)
            } else {
                let selection = viewModel.selectedContextBuilderSelection
                HStack(alignment: .center, spacing: 12) {
                    StableMenuButton(
                        items: { viewModel.contextBuilderAgentModelMenuItems(windowID: windowID) },
                        triggerStyle: .plain
                    ) {
                        HStack(spacing: 6) {
                            Image(systemName: "cpu")
                                .font(.callout)
                                .foregroundColor(.secondary)
                            Group {
                                if let selection {
                                    AgentModelSelectionSummaryLabel(
                                        agentKind: selection.agent,
                                        rawModel: selection.modelRaw,
                                        title: viewModel.selectedContextBuilderTitle,
                                        iconFont: .caption
                                    )
                                } else {
                                    Text(viewModel.selectedContextBuilderTitle)
                                }
                            }
                            .font(.callout)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.secondary.opacity(0.1))
                        .cornerRadius(6)
                    }

                    if let selection, let providerID = selection.agent.acpProviderID {
                        let expectedScope = viewModel.editingScope
                        let expectedModelRaw = selection.modelRaw
                        ACPModelParameterProbeView(
                            modelRaw: expectedModelRaw,
                            providerID: providerID,
                            probeContext: .resolved(promptVM.activeWorkspaceRootPath),
                            pinnedValueRaw: viewModel.contextBuilderThinkingParameterValueRaw,
                            isEnabled: true
                        ) { configID, value in
                            viewModel.setContextBuilderModelParameter(
                                ACPModelParameterSelection.thinkingPin(
                                    configID: configID,
                                    valueRaw: value,
                                    providerID: providerID,
                                    modelRaw: expectedModelRaw
                                ),
                                expectedProviderID: providerID,
                                expectedModelRaw: expectedModelRaw,
                                expectedScope: expectedScope
                            )
                        }
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: - Role Defaults

    private var roleDefaultsSection: some View {
        settingsCard {
            sectionHeader(title: "Role defaults", subtitle: "Choose a model and its supported effort for each role.")

            roleLabelDiscoveryRestrictionToggle

            if !viewModel.hasConnectedCLIProvider {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundColor(.secondary)
                    Text("Connect a CLI provider to configure role defaults.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer(minLength: 0)
                    Button {
                        onNavigate?(.cliProviders)
                    } label: {
                        Label("Connect in CLI Providers", systemImage: "terminal")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color.primary.opacity(0.03))
                .cornerRadius(6)
            } else {
                let roles = viewModel.roleDefaultsResolutions
                ForEach([AgentTaskLabelKind.pair, .engineer, .design, .explore], id: \.self) { role in
                    if let resolution = roles.first(where: { $0.role == role }) {
                        roleDefaultRow(resolution)
                    }
                }
                if viewModel.roleDefaultsHasOverrides {
                    HStack {
                        Spacer()
                        Button("Clear All Pins") {
                            viewModel.clearAllRolePins()
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(.accentColor)
                        .font(.caption)
                    }
                }
            }
        }
    }

    /// Toggle that controls whether MCP `agent_manage list_agents` advertises
    /// the extra per-agent compound model catalog in addition to the four
    /// sub-agent role labels and their concrete mappings. Lives directly under
    /// the section header so it's visually tied to the role default rows it
    /// governs.
    ///
    /// SEARCH-HELPER: hide non-role MCP models, restrict MCP discovery toggle,
    /// list_agents model catalog UI
    private var roleLabelDiscoveryRestrictionToggle: some View {
        Toggle(isOn: Binding(
            get: { viewModel.restrictMCPAgentDiscoveryToRoleLabels },
            set: { viewModel.restrictMCPAgentDiscoveryToRoleLabels = $0 }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hide non-role models from MCP agents")
                    .font(.callout)
                Text("Other models can still be requested by ID.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
        .padding(8)
        .background(Color.primary.opacity(0.03))
        .cornerRadius(6)
    }

    private func roleDefaultRow(_ resolution: MCPAgentRoleDefaultsService.RoleDefaultResolution) -> some View {
        let copy: (name: String, subtitle: String) = switch resolution.role {
        case .pair: ("Default assistant", "Used for new helpers when no role or model is chosen.")
        case .engineer: ("Developer", "Writes, fixes and tests code.")
        case .design: ("Planner & Designer", "Plans architecture and designs how features work.")
        case .explore: ("Explorer", "Reads and maps the codebase.")
        }

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: iconForRole(resolution.role))
                    .font(.callout)
                    .foregroundColor(colorForRole(resolution.role))
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    Text(copy.name)
                        .font(.caption.bold())
                    Text(copy.subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                StableMenuButton(
                    items: { viewModel.roleDefaultMenuItems(for: resolution) },
                    triggerStyle: .plain
                ) {
                    HStack(spacing: 4) {
                        Image(systemName: resolution.effective.agent.iconName)
                            .font(.system(size: 11))
                        AgentModelSelectionSummaryLabel(
                            agentKind: resolution.effective.agent,
                            rawModel: resolution.effective.modelRaw,
                            title: resolution.effectiveDisplayName,
                            iconFont: .system(size: 9, weight: .semibold)
                        )
                        .font(.system(size: 11))
                        .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(4)
                }
                .fixedSize()
                .accessibilityLabel("\(copy.name) model")
                .accessibilityValue(resolution.effectiveDisplayName)

                if let providerID = resolution.effective.agent.acpProviderID {
                    // Capture the write target at render time; the view model re-checks it against
                    // LIVE state before writing, so a stale menu (a scope switch while it was
                    // open leaves the discovery key identical) cannot write to the old scope.
                    let expectedScope = viewModel.editingScope
                    let expectedModelRaw = resolution.effective.modelRaw
                    ACPModelParameterProbeView(
                        modelRaw: expectedModelRaw,
                        providerID: providerID,
                        probeContext: .resolved(promptVM.activeWorkspaceRootPath),
                        pinnedValueRaw: resolution.thinkingParameterValueRaw
                    ) { configID, value in
                        viewModel.setRoleModelParameter(
                            ACPModelParameterSelection.thinkingPin(
                                configID: configID,
                                valueRaw: value,
                                providerID: providerID,
                                modelRaw: expectedModelRaw
                            ),
                            for: resolution.role,
                            expectedProviderID: providerID,
                            expectedModelRaw: expectedModelRaw,
                            expectedScope: expectedScope
                        )
                    }
                }
            }

            let pinState = resolution.pinState
            if let message = pinState.message {
                HStack(spacing: 6) {
                    Text(message)
                        .font(.caption2)
                        .foregroundColor(pinState.usesWarningStyle ? .orange : .secondary)
                    Button("Use default") {
                        viewModel.clearRolePin(resolution.role)
                    }
                    .accessibilityLabel("Use default for \(copy.name)")
                    .font(.caption2)
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                }
                .padding(.leading, 30)
            }
        }
    }

    private func iconForRole(_ role: AgentModelCatalog.TaskLabelKind) -> String {
        switch role {
        case .explore: "magnifyingglass"
        case .engineer: "hammer.fill"
        case .pair: "person.2.fill"
        case .design: "paintbrush.fill"
        }
    }

    private func colorForRole(_ role: AgentModelCatalog.TaskLabelKind) -> Color {
        switch role {
        case .explore: .teal
        case .engineer: .blue
        case .pair: .purple
        case .design: .orange
        }
    }

    // MARK: - Model options

    private var relatedSettingsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Model options")
                .font(.headline)
                .foregroundColor(.secondary)

            linkRow(icon: "slider.horizontal.3", title: "Per-model options", detail: "Streaming, diff editing, API and temperature.", tab: .modelOverrides)
            linkRow(
                icon: "cpu",
                title: "Oracle Model Presets",
                detail: "Named Oracle model choices exposed to MCP clients.",
                tab: .modelPresets
            )
        }
        .padding(.top, 8)
    }

    private var syncToggleRow: some View {
        Toggle(isOn: Binding(
            get: { viewModel.syncChatWithOracle },
            set: { viewModel.syncChatWithOracle = $0 }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Keep Built-in Chat Model synced with Oracle Model")
                    .font(.callout)
                Text("When on, picking an Oracle model updates the Built-in Chat model to match. Turn off to override chat independently.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
    }

    private var builtinChatRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(title: "Built-in Chat Model", subtitle: "Used by RepoPrompt's built-in chat UI (not Agent Mode). Defaults to the Oracle Model unless overridden here.")

            HStack(alignment: .center, spacing: 12) {
                AIModelDropdown(
                    promptViewModel: promptVM,
                    showSettingsPopover: $showSettingsPopover,
                    windowID: windowID,
                    useBorderlessStyle: false,
                    isInGeneralSettings: true,
                    destination: viewModel.builtinChatModelDestination
                )
                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                Image(systemName: "cpu")
                    .foregroundColor(.secondary)
                    .font(.caption)
                Text("Using: \(viewModel.currentBuiltinChatModelName)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Helpers

    private func settingsCard(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
        )
    }

    private func sectionHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func linkRow(icon: String, title: String, detail: String, tab: SettingsTab) -> some View {
        Button {
            onNavigate?(tab)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.callout)
                    .frame(width: 18, alignment: .center)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout).bold()
                        .foregroundColor(.primary)
                    Text(detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onNavigate == nil)
    }
}

// Preview intentionally omitted: the view requires full PromptViewModel /
// ContextBuilderAgentViewModel / APISettingsViewModel instances that are only
// available through a live `WindowState`.
