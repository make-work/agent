import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import RepoPromptShared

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
/// Context Builder agent, MCP role defaults, and (RepoPrompt CE only) the
/// Built-in Chat model override.
struct AgentModelsSettingsView: View {
    @ObservedObject var promptVM: PromptViewModel
    @ObservedObject var apiSettingsVM: APISettingsViewModel
    let windowID: Int
    let workspaceID: UUID?
    let workspaceName: String?
    let product: MCPFilesystemIdentity.Product
    var onNavigate: ((SettingsTab) -> Void)?

    @StateObject private var viewModel: AgentModelsSettingsViewModel
    @State private var showSettingsPopover: Bool = false
    @State private var pendingCopy: AgentModelsSettingsViewModel.ProfileCopy?

    init(
        promptVM: PromptViewModel,
        apiSettingsVM: APISettingsViewModel,
        windowID: Int,
        workspaceID: UUID? = nil,
        workspaceName: String? = nil,
        settingsManager: (any SettingsManaging)? = nil,
        product: MCPFilesystemIdentity.Product = MCPFilesystemIdentity.current.product,
        onNavigate: ((SettingsTab) -> Void)? = nil,
        viewModel: AgentModelsSettingsViewModel? = nil
    ) {
        self.promptVM = promptVM
        self.apiSettingsVM = apiSettingsVM
        self.windowID = windowID
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.product = product
        self.onNavigate = onNavigate
        _viewModel = StateObject(wrappedValue: viewModel ?? AgentModelsSettingsViewModel(
            apiSettingsVM: apiSettingsVM,
            workspaceID: workspaceID,
            workspaceName: workspaceName,
            settingsManager: settingsManager
        ))
    }

    var body: some View {
        VStack(spacing: 0) {
            scopeBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    guidanceSection
                    roleDefaultsSection
                    oracleSection
                    if SettingsTab.showsBuiltInChatModelSettings(for: product) {
                        settingsCard {
                            syncToggleRow
                            if !viewModel.syncChatWithOracle {
                                builtinChatRow
                            }
                        }
                    }
                    if viewModel.hasWorkspace {
                        scopeCopySettingsFooter
                    }
                    Divider()
                    relatedSettingsSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .onAppear {
            viewModel.updateWorkspaceContext(workspaceID: workspaceID, workspaceName: workspaceName)
        }
        .onChange(of: workspaceID) { _, newWorkspaceID in
            viewModel.updateWorkspaceContext(workspaceID: newWorkspaceID, workspaceName: workspaceName)
        }
        .onChange(of: workspaceName) { _, newWorkspaceName in
            viewModel.updateWorkspaceContext(workspaceID: workspaceID, workspaceName: newWorkspaceName)
        }
        .confirmationDialog(
            "Replace saved models and guidance?",
            isPresented: Binding(get: { pendingCopy != nil }, set: { if !$0 { pendingCopy = nil } }),
            titleVisibility: .visible, presenting: pendingCopy
        ) { copy in
            Button(copy.destination == .global ? "Copy to Global" : "Copy to Workspace", role: .destructive) {
                viewModel.confirmCopy(copy)
            }
            Button("Cancel", role: .cancel) {}
        } message: { copy in
            Text(
                copy.destination == .global
                    ? "This replaces the shared models and guidance for every workspace using global settings."
                    : "This replaces this workspace’s models and guidance with the global defaults and enables overrides."
            )
        }
    }

    // MARK: - Scope routing

    private var scopeBar: some View {
        let target = viewModel.editTarget
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Default Models")
                    .font(.title2).bold()
                    .fixedSize()
                Spacer(minLength: 0)
                if let name = viewModel.workspaceDisplayName {
                    Text(name)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .hoverTooltip(name)
                }
            }
            if viewModel.hasWorkspace {
                Picker("Default Models scope", selection: Binding(
                    get: { viewModel.inheritanceMode },
                    set: { viewModel.setInheritanceMode($0, target: target) }
                )) {
                    Text("Use global").tag(AgentModelsInheritanceMode.useGlobalSettings)
                    Text("Use workspace overrides").tag(AgentModelsInheritanceMode.useWorkspaceOverrides)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Default Models scope")
            }
            Text(scopeRoutingExplanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var scopeRoutingExplanation: String {
        guard viewModel.hasWorkspace else {
            return "Editing global defaults for new tasks. Open a workspace to set overrides."
        }
        return viewModel.isEditingWorkspaceSettings
            ? "Changes apply to new tasks in this workspace only."
            : "Changes apply to new tasks in every workspace using global settings."
    }

    private var scopeCopySettingsFooter: some View {
        let target = viewModel.editTarget
        return VStack(alignment: .leading, spacing: 8) {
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
                    pendingCopy = viewModel.prepareCopy(from: target)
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
        settingsCard {
            sectionHeader(title: "Model guidance", subtitle: "For agents choosing helpers. Your explicit choice wins. Don’t include secrets.")
            guidanceEditor(
                "Model guidance", text: $viewModel.modelGuidanceDraft, height: 80,
                hasConflict: viewModel.modelGuidanceHasConflict,
                canSave: viewModel.isModelGuidanceDraftDirty,
                canRestore: viewModel.canRestoreDefaultModelGuidance,
                save: { viewModel.saveModelGuidanceDraft() },
                restore: { viewModel.restoreDefaultModelGuidance() },
                reload: viewModel.reloadModelGuidanceDraft
            )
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

            guidanceEditor(
                "Oracle reconciliation guidance", text: $viewModel.oracleReconciliationGuidanceDraft, height: 160,
                hasConflict: viewModel.oracleGuidanceHasConflict,
                canSave: viewModel.isOracleGuidanceDraftDirty,
                canRestore: viewModel.isOracleGuidanceDraftDirty || viewModel.profileSnapshot.oracleReconciliationGuidance != nil,
                save: { viewModel.saveOracleReconciliationGuidanceDraft() },
                restore: { viewModel.restoreDefaultOracleReconciliationGuidance() },
                reload: viewModel.reloadOracleReconciliationGuidanceDraft
            )
        }
    }

    @ViewBuilder
    private func guidanceEditor(
        _ label: String, text: Binding<String>, height: CGFloat,
        hasConflict: Bool, canSave: Bool, canRestore: Bool,
        save: @escaping () -> Void, restore: @escaping () -> Void, reload: @escaping () -> Void
    ) -> some View {
        TextEditor(text: text)
            .font(.body)
            .scrollContentBackground(.hidden)
            .frame(height: height)
            .padding(6)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
            }
            .accessibilityLabel(label)

        if hasConflict {
            Text("Settings or scope changed while you were editing. Reload the current text before saving; this discards your draft.")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Button("Save", action: save)
                .disabled(hasConflict || !canSave)
                .accessibilityLabel("Save \(label)")
            Button("Restore Default", action: restore)
                .disabled(hasConflict || !canRestore)
                .accessibilityLabel("Restore default \(label)")
            if hasConflict {
                Button("Reload Current Text", action: reload)
                    .accessibilityLabel("Reload \(label)")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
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

    // MARK: - Role defaults

    private var roleDefaultsSection: some View {
        settingsCard {
            Text("Role defaults").font(.headline)
            RoleModelRows(
                viewModel: viewModel, target: viewModel.editTarget, apiSettingsVM: apiSettingsVM,
                promptVM: promptVM, root: promptVM.activeWorkspaceRootPath,
                windowID: windowID, onNavigate: onNavigate
            ).equatable()
            Divider()
            roleLabelDiscoveryRestrictionToggle
        }
    }

    /// Toggle that controls whether MCP `agent_manage list_agents` advertises
    /// the extra per-agent compound model catalog in addition to the four
    /// sub-agent role labels and their concrete mappings.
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
}

/// Typing in either guidance editor doesn't change the role inputs. Observe the window's
/// provider publications directly: verification can complete without a profile change.
private struct RoleModelRows: View, Equatable {
    let viewModel: AgentModelsSettingsViewModel
    let target: AgentModelsSettingsViewModel.EditTarget
    @ObservedObject var apiSettingsVM: APISettingsViewModel
    let promptVM: PromptViewModel
    let root: String?
    let windowID: Int
    let onNavigate: ((SettingsTab) -> Void)?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewModel === rhs.viewModel && lhs.target == rhs.target && lhs.root == rhs.root && lhs.windowID == rhs.windowID
    }

    var body: some View {
        let rows = viewModel.rolePickers
        ForEach(rows, id: \.role) { picker in
            roleDefaultRow(picker)
        }
        if rows.contains(where: { $0.state == .unavailable || $0.state == .noCommonModel }) {
            Button {
                onNavigate?(.cliProviders)
            } label: {
                Label("Open CLI Providers", systemImage: "terminal")
            }
            .disabled(onNavigate == nil)
        }
    }

    private func roleDefaultRow(_ picker: AgentModelsSettingsViewModel.RolePicker) -> some View {
        let (name, hint) = switch picker.role {
        case .pair: ("Default assistant", "Used for new helpers when no role or model is chosen.")
        case .engineer: ("Developer", "Writes, fixes and tests code.")
        case .design: ("Planner & Designer", "Plans architecture and designs how features work.")
        case .explore: ("Explorer & Context Builder", "Sets the model and effort for both.")
        }
        let shared = picker.role == .explore
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconForRole(picker.role))
                .foregroundColor(colorForRole(picker.role))
                .frame(width: 20, height: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    .hoverTooltip(hint)
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 26)
                if let warning = picker.warning {
                    Text(warning)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let detail = picker.detail {
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if picker.hasPin {
                    Button(shared ? "Reset both" : "Use default") {
                        viewModel.clearRolePin(picker)
                    }
                    .buttonStyle(.link)
                    .accessibilityLabel("Use automatic selection for \(name)")
                }
            }
            .font(.caption)
            .layoutPriority(1)
            Spacer(minLength: 0)
            roleModelButton(picker, name: name)
                .frame(minWidth: 140, alignment: .trailing)
                .accessibilityHint(hint)
            if let selection = picker.selection, let provider = picker.effortProvider {
                ACPModelParameterProbeView(
                    modelRaw: selection.modelRaw, providerID: provider,
                    probeContext: .resolved(root), pinnedValueRaw: picker.thinkingPin?.valueRaw
                ) { configID, value, observation in
                    guard promptVM.activeWorkspaceRootPath == root,
                          promptVM.currentWorkspaceID == picker.target.workspaceID else { return }
                    viewModel.setRoleEffort(
                        for: picker, configID: configID, value: value, workspacePath: root, observation: observation
                    )
                }
            }
        }
    }

    private func roleModelButton(_ picker: AgentModelsSettingsViewModel.RolePicker, name: String) -> some View {
        StableMenuButton(
            items: { viewModel.roleModelMenuItems(for: picker, windowID: windowID) },
            triggerStyle: .plain
        ) {
            HStack(spacing: 5) {
                if let selection = picker.selection {
                    AgentModelSelectionSummaryLabel(
                        agentKind: selection.agent, rawModel: selection.modelRaw, title: picker.title
                    )
                } else {
                    Text(picker.title)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .lineLimit(2)
            .truncationMode(.middle)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
        }
        .disabled(picker.state != .ready || apiSettingsVM.hasPreparedForWindowClose)
        .hoverTooltip(picker.title)
        .accessibilityLabel("\(name) model")
        .accessibilityValue(picker.title)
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
}

extension AgentModelsSettingsView {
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
