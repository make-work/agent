import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptSettingsCore

//
//  AgentModelsSettingsViewModel.swift
//  RepoPrompt
//
//  View model for AgentModelsSettingsView — the unified home for every
//  agent-mode model decision (Oracle, Built-in Chat, Context Builder agent,
//  and MCP agent role defaults).
//
//  SEARCH-HELPER: Agent Models, Oracle Model, Built-in Chat Model,
//  Context Builder Agent, Agent Role Defaults, Planning Model,
//  sync toggle, workspace overrides
//
//  Related:
//  - Page:          /RepoPrompt/Views/Settings/AgentModelsSettingsView.swift
//  - Role defaults: /RepoPrompt/Services/MCP/Agent/MCPAgentRoleDefaultsService.swift
//  - Sync key:      /RepoPrompt/Models/Settings/GlobalSettingsManager.swift
//

import Combine
import Foundation
import OSLog
import RepoPromptDomainRuntime
import SwiftUI

@MainActor
final class AgentModelsSettingsViewModel: ObservableObject {
    // MARK: - Dependencies

    let apiSettingsVM: APISettingsViewModel
    private let settingsManager: any SettingsManaging
    private let notificationCenter: NotificationCenter

    // MARK: - Published state

    @Published private(set) var workspaceID: UUID?
    @Published private(set) var workspaceName: String?
    @Published private(set) var inheritanceMode: AgentModelsInheritanceMode
    @Published private(set) var profileSnapshot: AgentModelsSettingsProfile
    @Published var modelGuidanceDraft: String
    @Published var oracleReconciliationGuidanceDraft: String
    @Published var syncChatWithOracle: Bool {
        didSet {
            guard !isReloadingScopedState, oldValue != syncChatWithOracle else { return }
            updateSelectedProfile(reason: "agent_models.sync_toggle") { profile in
                let planningModelRaw = profile.planningModelRaw?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let canEnableSync = planningModelRaw?.isEmpty == false
                profile.syncChatModelWithOracle = syncChatWithOracle && canEnableSync
                if profile.syncChatModelWithOracle,
                   profile.preferredComposeModelRaw != profile.planningModelRaw
                {
                    profile.preferredComposeModelRaw = profile.planningModelRaw
                }
            }
        }
    }

    /// When `true`, MCP `agent_manage list_agents` hides the extra per-agent
    /// compound model catalog while keeping the four sub-agent role labels
    /// (`explore`, `engineer`, `pair`, `design`) and their concrete model
    /// mappings visible. Manually supplied compound model IDs remain accepted by
    /// the resolver for backwards compatibility.
    ///
    /// SEARCH-HELPER: restrict MCP discovery catalog, role-label mappings,
    /// MCP list_agents filtering, hide non-role model IDs
    @Published var restrictMCPAgentDiscoveryToRoleLabels: Bool {
        didSet {
            guard !isReloadingScopedState, oldValue != restrictMCPAgentDiscoveryToRoleLabels else { return }
            updateSelectedProfile(reason: "agent_models.hide_non_role_toggle") { profile in
                profile.restrictMCPAgentDiscoveryToRoleLabels = restrictMCPAgentDiscoveryToRoleLabels
            }
        }
    }

    // MARK: - Bookkeeping

    private static let logger = Logger(subsystem: "com.repoprompt.agents", category: "AgentModelsSettings")

    private var cancellables = Set<AnyCancellable>()
    private var isReloadingScopedState = false
    // The draft depends only on guidance and scope; unrelated refreshed profile edits are safe.
    private var modelGuidanceBaseline: (workspaceID: UUID?, scope: AgentModelsEditingScope, text: String?)
    private var oracleGuidanceDraftScope: AgentModelsEditingScope
    private var oracleGuidanceDraftBaseline: String?

    // MARK: - Init

    init(
        apiSettingsVM: APISettingsViewModel,
        workspaceID: UUID? = nil,
        workspaceName: String? = nil,
        settingsManager: (any SettingsManaging)? = nil,
        settingsStore: GlobalSettingsStore? = nil,
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        let settingsManager: any SettingsManaging = settingsManager ?? settingsStore ?? GlobalSettingsStore.shared
        let initial = Self.liveScopedState(
            settingsManager: settingsManager,
            workspaceID: workspaceID
        )
        let initialProfile = initial.profile

        self.apiSettingsVM = apiSettingsVM
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        inheritanceMode = initial.inheritanceMode
        profileSnapshot = initialProfile
        let scope = AgentModelsEditingScope.resolve(workspaceID: workspaceID, inheritanceMode: initial.inheritanceMode)
        modelGuidanceDraft = initialProfile.modelGuidance ?? AgentModelsSettingsProfile.starterGuidance
        modelGuidanceBaseline = (workspaceID, scope, initialProfile.modelGuidance)
        oracleReconciliationGuidanceDraft = OracleGroupDeliveryContract.effectiveReconciliationGuidance(initialProfile.oracleReconciliationGuidance)
        oracleGuidanceDraftScope = scope
        oracleGuidanceDraftBaseline = initialProfile.oracleReconciliationGuidance
        self.settingsManager = settingsManager
        _ = defaults // Retained for initializer compatibility while storage lives in GlobalSettingsStore.
        self.notificationCenter = notificationCenter
        syncChatWithOracle = initialProfile.syncChatModelWithOracle
        restrictMCPAgentDiscoveryToRoleLabels = initialProfile.restrictMCPAgentDiscoveryToRoleLabels

        observeNotifications()
    }

    // MARK: - Public Derived Values

    var hasWorkspace: Bool {
        workspaceID != nil
    }

    var workspaceDisplayName: String? {
        let trimmed = workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    var editingScope: AgentModelsEditingScope {
        AgentModelsEditingScope.resolve(
            workspaceID: workspaceID,
            inheritanceMode: inheritanceMode
        )
    }

    var isEditingWorkspaceSettings: Bool {
        if case .workspace = editingScope {
            return true
        }
        return false
    }

    var availability: AgentModelCatalog.AvailabilityContext {
        apiSettingsVM.agentModeAvailabilityContext
    }

    var currentOracleModelName: String {
        displayName(forChatModelRaw: profileSnapshot.planningModelRaw, fallback: "Select an Oracle model")
    }

    var additionalOracleModelRaws: [String] {
        profileSnapshot.additionalOracleModelRaws
    }

    var oracleCount: Int {
        1 + additionalOracleModelRaws.count
    }

    var canAddOracle: Bool {
        let primary = profileSnapshot.planningModelRaw?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return primary?.isEmpty == false && oracleCount < OracleRosterContract.maximumCount
    }

    func oracleLabel(at index: Int) -> String {
        OracleRosterContract.displayLabel(laneIndex: index)
    }

    func oracleModelName(at index: Int) -> String {
        let raw = index == 0
            ? profileSnapshot.planningModelRaw
            : additionalOracleModelRaws.indices.contains(index - 1)
            ? additionalOracleModelRaws[index - 1]
            : nil
        return displayName(forChatModelRaw: raw, fallback: "Select an Oracle model")
    }

    var currentBuiltinChatModelName: String {
        let raw = profileSnapshot.syncChatModelWithOracle
            ? profileSnapshot.planningModelRaw
            : profileSnapshot.preferredComposeModelRaw
        return displayName(
            forChatModelRaw: raw,
            fallback: "Select a Built-in Chat model"
        )
    }

    /// The agent and model a run uses, so Settings never names another provider.
    var selectedContextBuilderSelection: AgentModelCatalog.NormalizedAgentSelection? {
        apiSettingsVM.contextBuilderSelection(for: profileSnapshot)
    }

    var selectedContextBuilderTitle: String {
        apiSettingsVM.contextBuilderTitle(for: profileSnapshot)
    }

    // MARK: - Model guidance draft

    private var modelGuidanceOverride: String? {
        let trimmed = modelGuidanceDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == AgentModelsSettingsProfile.starterGuidance ? nil : trimmed
    }

    var isModelGuidanceDraftDirty: Bool {
        (modelGuidanceOverride ?? AgentModelsSettingsProfile.starterGuidance)
            != (modelGuidanceBaseline.text ?? AgentModelsSettingsProfile.starterGuidance)
    }

    var modelGuidanceHasConflict: Bool {
        modelGuidanceBaseline != (workspaceID, editingScope, profileSnapshot.modelGuidance)
    }

    var canRestoreDefaultModelGuidance: Bool {
        !modelGuidanceHasConflict && (modelGuidanceBaseline.text != nil || modelGuidanceDraft != AgentModelsSettingsProfile.starterGuidance)
    }

    @discardableResult
    func saveModelGuidanceDraft() -> Bool {
        guard isModelGuidanceDraftDirty else { return false }
        return persistModelGuidance(modelGuidanceOverride)
    }

    @discardableResult
    func restoreDefaultModelGuidance() -> Bool {
        guard canRestoreDefaultModelGuidance else { return false }
        if modelGuidanceBaseline.text == nil {
            // Discard a local draft without writing a default or claiming a different scope.
            reloadScopedState()
            guard !modelGuidanceHasConflict else { return false }
            loadModelGuidanceDraft()
            return true
        }
        return persistModelGuidance(nil)
    }

    func reloadModelGuidanceDraft() {
        reloadScopedState()
        loadModelGuidanceDraft()
    }

    private func loadModelGuidanceDraft() {
        modelGuidanceBaseline = (workspaceID, editingScope, profileSnapshot.modelGuidance)
        modelGuidanceDraft = profileSnapshot.modelGuidance ?? AgentModelsSettingsProfile.starterGuidance
    }

    private func persistModelGuidance(_ text: String?) -> Bool {
        guard !modelGuidanceHasConflict else { return false }
        let accepted = updateSelectedProfile(reason: "agent_models.guidance") { $0.modelGuidance = text }
        if accepted { loadModelGuidanceDraft() }
        return accepted
    }

    // MARK: - Oracle reconciliation draft

    var isOracleGuidanceDraftDirty: Bool {
        oracleReconciliationGuidanceDraft != OracleGroupDeliveryContract.effectiveReconciliationGuidance(
            oracleGuidanceDraftBaseline
        )
    }

    /// Acceptance is not a disk-save receipt; the existing Settings persistence banner owns failures.
    @discardableResult
    func saveOracleReconciliationGuidanceDraft() -> Bool {
        guard isOracleGuidanceDraftDirty else { return false }
        let text = OracleGroupDeliveryContract.normalizedReconciliationGuidanceOverride(oracleReconciliationGuidanceDraft)
        return persistOracleGuidanceDraft(text)
    }

    @discardableResult
    func restoreDefaultOracleReconciliationGuidance() -> Bool {
        persistOracleGuidanceDraft(nil)
    }

    /// Explicitly discard the old draft and adopt the current live profile.
    func reloadOracleReconciliationGuidanceDraft() {
        reloadScopedState()
        loadOracleGuidanceDraft()
    }

    var oracleGuidanceHasConflict: Bool {
        oracleGuidanceDraftScope != editingScope
            || oracleGuidanceDraftBaseline != profileSnapshot.oracleReconciliationGuidance
    }

    private func loadOracleGuidanceDraft() {
        oracleGuidanceDraftScope = editingScope
        oracleGuidanceDraftBaseline = profileSnapshot.oracleReconciliationGuidance
        oracleReconciliationGuidanceDraft = OracleGroupDeliveryContract.effectiveReconciliationGuidance(profileSnapshot.oracleReconciliationGuidance)
    }

    private func persistOracleGuidanceDraft(_ text: String?) -> Bool {
        guard !oracleGuidanceHasConflict else { return false }
        let accepted = updateSelectedProfile(reason: "agent_models.oracle_guidance") { profile in
            profile.oracleReconciliationGuidance = text
        }
        if accepted {
            loadOracleGuidanceDraft()
        }
        // A rejected click is never retried against the refreshed cache.
        return accepted
    }

    // MARK: - Scope

    func updateWorkspaceContext(workspaceID: UUID?, workspaceName: String?) {
        guard self.workspaceID != workspaceID || self.workspaceName != workspaceName else { return }
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        reloadScopedState()
    }

    func setInheritanceMode(_ mode: AgentModelsInheritanceMode, target: EditTarget) {
        guard let workspaceID, inheritanceMode != mode, target == editTarget, targetIsLive(target) else { return }
        settingsManager.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: mode)
        reloadScopedState()
    }

    // MARK: - Destinations

    /// Destination for the Oracle model. Writes `planningModel` and, when the
    /// sync toggle is on, mirrors to `preferredComposeModel` in the selected
    /// global/workspace Agent Models profile.
    var oracleModelDestination: ModelDestination {
        let expectedScope = editingScope
        return ModelDestination(
            id: "agentModels.oracle",
            getter: { [weak self] in
                self?.profileSnapshot.planningModelRaw ?? ""
            },
            applier: { [weak self] rawValue in
                guard let self else { return }
                reloadScopedState()
                guard !rawValue.hasPrefix("cursor_custom_") || editingScope == expectedScope else { return }
                setOracleModel(raw: rawValue)
            }
        )
    }

    func additionalOracleModelDestination(at index: Int) -> ModelDestination {
        let expectedScope = editingScope
        let expectedRaw = additionalOracleModelRaws.indices.contains(index) ? additionalOracleModelRaws[index] : nil
        return ModelDestination(
            id: "agentModels.oracle.additional.\(index)",
            getter: { [weak self] in
                guard let self, additionalOracleModelRaws.indices.contains(index) else { return "" }
                return additionalOracleModelRaws[index]
            },
            applier: { [weak self] rawValue in
                guard let self else { return }
                reloadScopedState()
                if rawValue.hasPrefix("cursor_custom_") {
                    guard editingScope == expectedScope, additionalOracleModelRaws.indices.contains(index), additionalOracleModelRaws[index] == expectedRaw else { return }
                }
                setAdditionalOracleModel(raw: rawValue, at: index)
            }
        )
    }

    /// Destination for the Built-in Chat model. Writes `preferredComposeModel`
    /// and, when the sync toggle is on, mirrors to `planningModel` in the
    /// selected global/workspace Agent Models profile.
    var builtinChatModelDestination: ModelDestination {
        let expectedScope = editingScope
        return ModelDestination(
            id: "agentModels.builtinChat",
            getter: { [weak self] in
                self?.profileSnapshot.preferredComposeModelRaw ?? ""
            },
            applier: { [weak self] rawValue in
                guard let self else { return }
                reloadScopedState()
                guard !rawValue.hasPrefix("cursor_custom_") || editingScope == expectedScope else { return }
                setBuiltinChatModel(raw: rawValue)
            }
        )
    }

    // MARK: - Oracle / Built-in Chat setters

    func setOracleModel(raw: String) {
        updateSelectedProfile(reason: "agent_models.oracle_model") { profile in
            profile.planningModelRaw = raw
            guard profile.syncChatModelWithOracle else { return }
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                profile.syncChatModelWithOracle = false
            } else {
                profile.preferredComposeModelRaw = raw
            }
        }
    }

    func addOracle() {
        guard canAddOracle, let primary = profileSnapshot.planningModelRaw else { return }
        updateSelectedProfile(reason: "agent_models.oracle_add") { profile in
            profile.additionalOracleModelRaws.append(primary)
        }
    }

    func removeOracle(at index: Int) {
        guard additionalOracleModelRaws.indices.contains(index) else { return }
        updateSelectedProfile(reason: "agent_models.oracle_remove") { profile in
            profile.additionalOracleModelRaws.remove(at: index)
        }
    }

    func setAdditionalOracleModel(raw: String, at index: Int) {
        guard additionalOracleModelRaws.indices.contains(index) else { return }
        updateSelectedProfile(reason: "agent_models.oracle_model") { profile in
            profile.additionalOracleModelRaws[index] = raw
        }
    }

    func setBuiltinChatModel(raw: String) {
        updateSelectedProfile(reason: "agent_models.builtin_chat_model") { profile in
            profile.preferredComposeModelRaw = raw
            guard profile.syncChatModelWithOracle else { return }
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                profile.syncChatModelWithOracle = false
            } else {
                profile.planningModelRaw = raw
            }
        }
    }

    // MARK: - Copy Actions

    struct ProfileCopy: Equatable {
        let source: EditTarget
        let destination: AgentModelsEditingScope
        let previous: AgentModelsSettingsProfile?
    }

    func prepareCopy(from source: EditTarget) -> ProfileCopy? {
        guard let workspaceID, source == editTarget, targetIsLive(source) else { return nil }
        if isEditingWorkspaceSettings {
            return ProfileCopy(source: source, destination: .global, previous: settingsManager.globalAgentModelsProfile())
        }
        return ProfileCopy(source: source, destination: .workspace(workspaceID), previous: settingsManager.workspaceAgentModelsProfile(for: workspaceID))
    }

    func confirmCopy(_ copy: ProfileCopy) {
        guard prepareCopy(from: copy.source) == copy else { return }
        settingsManager.copyAgentModelsProfile(from: copy.source.scope, to: copy.destination)
        reloadScopedState()
    }

    private func targetIsLive(_ target: EditTarget) -> Bool {
        let live = Self.liveScopedState(settingsManager: settingsManager, workspaceID: workspaceID)
        guard live.inheritanceMode == inheritanceMode, live.profile == target.profile else {
            reloadScopedState()
            return false
        }
        return true
    }

    /// A native menu can outlive the view that opened it. Check its original target even if
    /// a notification has already refreshed the cache (including global → global switches).
    struct EditTarget: Equatable {
        let workspaceID: UUID?
        let scope: AgentModelsEditingScope
        let profile: AgentModelsSettingsProfile
    }

    var editTarget: EditTarget {
        EditTarget(workspaceID: workspaceID, scope: editingScope, profile: profileSnapshot)
    }

    // MARK: - Role defaults

    struct RolePicker {
        enum State: Equatable {
            case checking, unavailable, noCommonModel, ready
        }

        let role: AgentTaskLabelKind
        let target: EditTarget
        let state: State
        let hasPin: Bool
        var selection: AgentModelCatalog.NormalizedAgentSelection?
        var modelName: String?
        var thinkingPin: ACPModelParameterSelection?
        var warning: String?
        var detail: String?

        var effortProvider: ACPProviderID? {
            guard state == .ready, warning == nil, let selection, let provider = selection.agent.acpProviderID,
                  provider == .openCode || provider == .cursor else { return nil }
            if role == .explore {
                guard let saved = target.profile.mcpAgentRoleOverrides?[role.rawValue].flatMap(AgentModelSelectionID.parse),
                      saved.agentRaw == selection.agent.rawValue, saved.modelRaw == selection.modelRaw,
                      target.profile.contextBuilderAgentRaw == saved.agentRaw,
                      target.profile.contextBuilderModelsByAgent?[saved.agentRaw] == saved.modelRaw else { return nil }
            }
            return provider
        }

        var title: String {
            switch state {
            case .checking: "Checking agents…"
            case .unavailable: "None available"
            case .noCommonModel: "No shared model"
            case .ready: modelName ?? "Choose model"
            }
        }
    }

    /// The two operations share a picker, not a runtime policy. Keep only concrete, exact
    /// model IDs (including effort) available on both surfaces, in Explorer menu order.
    private struct RoleCatalog {
        let availability: AgentModelCatalog.AvailabilityContext
        let builder: AgentModelCatalog.AvailabilityContext?

        var agents: [AgentProviderKind] {
            let candidates = AgentModelCatalog.selectableAgents(availability: availability, surface: builder == nil ? .general : .headless)
            guard let builder else { return candidates }
            return candidates.filter {
                AgentModelCatalog.AgentSelectionSurface.contextBuilder.eligibility(for: $0, availability: builder).isEligible
            }
        }

        func options(for agent: AgentProviderKind) -> [AgentModelOption] {
            guard let builder else { return AgentModelCatalog.options(for: agent, availability: availability) }
            let headless = AgentModelCatalog.options(for: agent, availability: availability, surface: .headless)
            guard !headless.isEmpty else { return [] }
            let validated = AgentModelCatalog.options(for: agent, availability: builder, surface: .contextBuilder)
            let allowed = Set(validated.lazy.filter(Self.isConcrete).map(\.rawValue))
            return headless.filter { Self.isConcrete($0) && allowed.contains($0.rawValue) }
        }

        private static func isConcrete(_ option: AgentModelOption) -> Bool {
            !option.isPlaceholderDefault && !option.rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var sharedCatalog: RoleCatalog? {
        // This edits defaults for future runs. Turning Builder off doesn't turn Explorer off.
        guard apiSettingsVM.isContextBuilderProviderValidationComplete else { return nil }
        return RoleCatalog(availability: availability, builder: apiSettingsVM.contextBuilderRestorationAvailabilityContext)
    }

    private var roleStore: AgentModelsProfileRoleDefaultsStore {
        AgentModelsProfileRoleDefaultsStore(
            overrides: profileSnapshot.mcpAgentRoleOverrides,
            roleModelParameters: profileSnapshot.mcpAgentRoleModelParameters
        )
    }

    var rolePickers: [RolePicker] {
        let target = editTarget
        let available = availability
        let general = RoleCatalog(availability: available, builder: nil)
        let hasAgents = !general.agents.isEmpty
        let roles = MCPAgentRoleDefaultsService.resolutions(availability: available, settingsStore: roleStore)
        return [AgentTaskLabelKind.pair, .engineer, .design, .explore].map { role in
            let resolution = roles.first { $0.role == role }
            let shared = role == .explore
            let hasOverride = target.profile.mcpAgentRoleOverrides?[role.rawValue] != nil
            let state: RolePicker.State
            if shared && !apiSettingsVM.isContextBuilderProviderValidationComplete {
                state = .checking
            } else if !hasAgents {
                state = .unavailable
            } else if shared, let catalog = sharedCatalog {
                state = catalog.agents.contains { !catalog.options(for: $0).isEmpty } ? .ready : .noCommonModel
            } else {
                state = .ready
            }
            var picker = RolePicker(
                role: role, target: target, state: state,
                hasPin: hasOverride || (shared && target.profile.contextBuilderAgentRaw != nil)
            )
            if shared, let conflict = savedDiscoveryConflict {
                picker.warning = conflict.warning
                picker.detail = conflict.choices
                return picker
            }
            guard state == .ready else { return picker }

            // An explicit choice can run even when the provider has no automatic role candidate.
            if let resolution {
                picker.selection = resolution.effective
                picker.modelName = resolution.effectiveDisplayName
                picker.thinkingPin = resolution.modelParameters.last { $0.kind == .thinking }
                if resolution.pinState.usesWarningStyle { picker.warning = resolution.pinState.message }
            } else if let stored = MCPAgentRoleDefaultsService.executableStoredSelection(
                for: role, overrides: target.profile.mcpAgentRoleOverrides,
                roleModelParameters: target.profile.mcpAgentRoleModelParameters, availability: available
            ) {
                picker.selection = stored.selection
                picker.modelName = Self.modelName(stored.selection, availability: available)
                picker.thinkingPin = stored.modelParameters.last { $0.kind == .thinking }
            } else if hasOverride {
                picker.warning = "Saved model unavailable."
            }
            if shared { describeDiscoverySelection(&picker, availability: available) }
            return picker
        }
    }

    private static func modelName(_ selection: AgentModelCatalog.NormalizedAgentSelection, availability: AgentModelCatalog.AvailabilityContext) -> String {
        let name = AgentModelCatalog.displayName(for: selection.modelRaw, agentKind: selection.agent, availability: availability)
        return "\(selection.agent.displayName) · \(name)"
    }

    /// Compare saved intent, never recommendations, inactive provider memory or a transient fallback.
    private var savedDiscoveryConflict: (warning: String, choices: String)? {
        let key = AgentTaskLabelKind.explore.rawValue
        guard let explorer = profileSnapshot.mcpAgentRoleOverrides?[key].flatMap(AgentModelSelectionID.parse),
              let agent = profileSnapshot.contextBuilderAgentRaw, !agent.contains(":"),
              let model = profileSnapshot.contextBuilderModelsByAgent?[agent],
              let builder = AgentModelSelectionID.parse("\(agent):\(model)") else { return nil }
        func effort(_ id: AgentModelSelectionID, _ pins: [ACPModelParameterSelection]?) -> String? {
            guard let provider = AgentProviderKind(rawValue: id.agentRaw)?.acpProviderID else { return nil }
            let identity = ACPModelParameterIdentity(providerID: provider, baseModelRaw: id.modelRaw, kind: .thinking)
            return pins?.last { $0.identity == identity }?.valueRaw
        }
        let left = effort(explorer, profileSnapshot.mcpAgentRoleModelParameters?[key])
        let right = effort(builder, profileSnapshot.contextBuilderModelParametersByAgent?[agent])
        guard explorer != builder || left != right else { return nil }
        func name(_ id: AgentModelSelectionID, _ pin: String?) -> String {
            let provider = AgentProviderKind(rawValue: id.agentRaw)?.displayName ?? id.agentRaw
            return "\(provider) · \(id.modelRaw)" + (pin.map { " · \($0)" } ?? "")
        }
        let choices = "Explorer: \(name(explorer, left))\nContext Builder: \(name(builder, right))"
        let warning = explorer == builder ? "Efforts differ. A model pick resets both efforts." : "Saved models differ. Choosing one replaces both."
        return (warning, choices)
    }

    private func describeDiscoverySelection(_ picker: inout RolePicker, availability: AgentModelCatalog.AvailabilityContext) {
        let builder = selectedContextBuilderSelection
        let savedAgent = profileSnapshot.contextBuilderAgentRaw
        if let issue = ContextBuilderSelectionResolver.savedSelectionIssue(
            agentRaw: savedAgent, modelRaw: savedAgent.flatMap { profileSnapshot.contextBuilderModelsByAgent?[$0] },
            availability: apiSettingsVM.contextBuilderRestorationAvailabilityContext
        ) {
            picker.warning = issue
        }
        if let selection = picker.selection,
           !AgentModelCatalog.AgentSelectionSurface.headless.eligibility(for: selection.agent, availability: availability).isEligible {
            picker.warning = "\(selection.agent.displayName) can’t run Explorer."
            picker.modelName = nil
        }
        guard picker.warning == nil, let builder, picker.selection == builder else {
            picker.detail = "Explorer: \(picker.modelName ?? "None available") · Context Builder: \(selectedContextBuilderTitle)"
            picker.selection = nil
            picker.modelName = nil
            picker.thinkingPin = nil
            return
        }
    }

    // MARK: - Role menu and effort actions

    private func catalog(for picker: RolePicker) -> RoleCatalog? {
        guard picker.state == .ready, picker.target == editTarget, !apiSettingsVM.hasPreparedForWindowClose else { return nil }
        return picker.role == .explore ? sharedCatalog : RoleCatalog(availability: availability, builder: nil)
    }

    func roleModelMenuItems(for picker: RolePicker, windowID: Int) -> [StableMenuItem] {
        guard let catalog = catalog(for: picker) else { return [] }
        var items = catalog.agents.compactMap { agent -> StableMenuItem? in
            let generation = AgentModelCatalogRuntime.shared.productionGeneration(for: agent)
            let options = catalog.options(for: agent)
            guard !options.isEmpty else { return nil }
            let apply: (AgentModelOption, EffortEdit) -> Void = { [weak self] option, effort in
                guard AgentModelCatalogRuntime.shared.productionGeneration(for: agent) == generation else { return }
                self?.selectRoleModel(.init(agent: agent, modelRaw: option.rawValue), for: picker, effort: effort)
            }
            let menu = AgentModelStableMenuItems.agentSubmenu(
                agentKind: agent,
                options: options,
                selectedAgent: picker.selection?.agent,
                selectedModelRaw: picker.selection?.modelRaw ?? "",
                includePlaceholderDefault: false,
                flattenSingleCodexGroups: true,
                cursorSelections: picker.thinkingPin.map { [$0] } ?? [],
                onSelectCursorParameter: { option, pin in apply(option, .replace(pin)) },
                onClearCursorParameter: { option, identity in
                    guard identity == ACPModelParameterIdentity(providerID: .cursor, baseModelRaw: option.rawValue, kind: .thinking) else { return }
                    apply(option, .replace(nil))
                }
            ) { _, option in apply(option, .keep) }
            return menu.submenuItems?.isEmpty == false ? menu : nil
        }
        if picker.role == .explore {
            AgentProviderSettingsMenuAction.appendStableMenuItem(
                to: &items, windowID: windowID, availableAgents: AgentModelCatalog.selectableAgents(availability: catalog.availability)
            )
        }
        return items
    }

    /// Ordinary role chips can pin a recommendation. A shared chip requires both explicit
    /// selections, so a fallback cannot become a saved default through an effort click.
    func setRoleEffort(
        for picker: RolePicker, configID: String, value: String?, workspacePath: String?,
        observation: OpenCodeACPModelParameterSnapshot?
    ) {
        guard let selection = picker.selection, let provider = picker.effortProvider,
              catalog(for: picker) != nil else { return }
        if !picker.hasPin {
            guard MCPAgentRoleDefaultsService.effectiveNormalizedSelection(
                for: picker.role, availability: availability, settingsStore: roleStore
            ) == selection else { return }
        }
        var pin: ACPModelParameterSelection?
        if let value {
            guard let definition = ACPModelParameterResolver.parameterSet(
                providerID: provider, selectedModelRaw: selection.modelRaw,
                workspacePath: workspacePath, openCodeParameters: observation
            )?.definition(kind: .thinking), definition.configID == configID,
                definition.choices.contains(where: { $0.rawValue == value }),
                let selectionPin = ACPModelParameterSelection.thinkingPin(
                    configID: configID, valueRaw: value, providerID: provider, modelRaw: selection.modelRaw
                )?.first else { return }
            pin = selectionPin
        } else if picker.thinkingPin == nil {
            return
        }
        selectRoleModel(selection, for: picker, effort: .replace(pin))
    }

    private enum EffortEdit {
        case keep
        case replace(ACPModelParameterSelection?)
    }

    private func selectRoleModel(
        _ selection: AgentModelCatalog.NormalizedAgentSelection, for picker: RolePicker, effort: EffortEdit
    ) {
        let agent = selection.agent
        let raw = selection.modelRaw
        guard let catalog = catalog(for: picker),
              catalog.options(for: agent).contains(where: { $0.rawValue == raw }),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let id = AgentModelSelectionID(agentRaw: agent.rawValue, modelRaw: raw)
        let shared = picker.role == .explore
        let key = picker.role.rawValue
        let accepted = updateSelectedProfile(
            reason: "agent_models.role_defaults", contextBuilderWriteIntent: shared ? .userInitiated : .preserveExistingOwnership
        ) { profile in
            var overrides = profile.mcpAgentRoleOverrides ?? [:]
            overrides[key] = id.rawValue
            profile.mcpAgentRoleOverrides = overrides
            if shared {
                profile.contextBuilderAgentRaw = id.agentRaw
                profile = profile.replacingContextBuilderModel(id.modelRaw, for: id.agentRaw)
            }
            guard let provider = agent.acpProviderID else { return }
            let identity = ACPModelParameterIdentity(providerID: provider, baseModelRaw: raw, kind: .thinking)
            let rolePins = profile.mcpAgentRoleModelParameters?[key] ?? []
            let builderPins = profile.contextBuilderModelParametersByAgent?[id.agentRaw] ?? []
            let pin: ACPModelParameterSelection?
            switch effort {
            case .keep:
                // Selecting a model never guesses which of two different efforts the user meant.
                guard shared, rolePins.last(where: { $0.identity == identity }) != builderPins.last(where: { $0.identity == identity }) else { return }
                pin = nil
            case let .replace(value):
                pin = value
            }
            func replacingThinking(in pins: [ACPModelParameterSelection]) -> [ACPModelParameterSelection] {
                pins.filter { $0.identity != identity } + (pin.map { [$0] } ?? [])
            }
            profile = profile.replacingRoleModelParameter(replacingThinking(in: rolePins), for: key, displayedSelectionID: id)
            if shared {
                profile = profile.replacingContextBuilderModelParameter(replacingThinking(in: builderPins), for: id.agentRaw, modelRaw: raw)
            }
        }
        // Preserve the independent role menus' last-used effort without writing it for a
        // rejected action or leaking the shared picker’s scoped effort into other roles.
        if accepted, !shared, case .keep = effort {
            AgentModelCatalog.updateLastUsedEffortIfEncoded(agentKind: agent, rawModel: raw)
        }
    }

    func clearRolePin(_ picker: RolePicker) {
        guard picker.hasPin, picker.target == editTarget, !apiSettingsVM.hasPreparedForWindowClose else { return }
        let shared = picker.role == .explore
        updateSelectedProfile(
            reason: "agent_models.role_reset", contextBuilderWriteIntent: shared ? .userInitiated : .preserveExistingOwnership
        ) { profile in
            var overrides = profile.mcpAgentRoleOverrides ?? [:]
            overrides[picker.role.rawValue] = nil
            profile.mcpAgentRoleOverrides = overrides.isEmpty ? nil : overrides
            if shared, let agent = profile.contextBuilderAgentRaw {
                // Clear the active choice, not other providers’ remembered models.
                profile = profile.replacingContextBuilderModel(nil, for: agent)
                profile.contextBuilderAgentRaw = nil
            }
        }
    }

    // MARK: - Private helpers

    private static func inheritanceMode(
        settingsManager: any SettingsManaging,
        workspaceID: UUID?
    ) -> AgentModelsInheritanceMode {
        guard let workspaceID else { return .useGlobalSettings }
        return settingsManager.workspaceAgentModelsSettings(for: workspaceID).inheritanceMode
    }

    private static func profile(
        settingsManager: any SettingsManaging,
        workspaceID: UUID?,
        inheritanceMode: AgentModelsInheritanceMode
    ) -> AgentModelsSettingsProfile {
        guard let workspaceID, inheritanceMode == .useWorkspaceOverrides else {
            return settingsManager.globalAgentModelsProfile()
        }
        return settingsManager.workspaceAgentModelsProfile(for: workspaceID)
            ?? settingsManager.effectiveAgentModelsProfile(workspaceID: workspaceID)
    }

    /// The store's current scoped state, read as one pair.
    ///
    /// Single owner of the read rule. `init`, `reloadScopedState()` and `updateSelectedProfile`
    /// all go through here, which is what makes the cache-vs-live comparison in
    /// `updateSelectedProfile` meaningful: two different read paths could report a difference
    /// that is not really there and reject every edit.
    private static func liveScopedState(
        settingsManager: any SettingsManaging,
        workspaceID: UUID?
    ) -> (inheritanceMode: AgentModelsInheritanceMode, profile: AgentModelsSettingsProfile) {
        let inheritanceMode = Self.inheritanceMode(
            settingsManager: settingsManager,
            workspaceID: workspaceID
        )
        let profile = Self.profile(
            settingsManager: settingsManager,
            workspaceID: workspaceID,
            inheritanceMode: inheritanceMode
        )
        return (inheritanceMode, profile)
    }

    private func observeNotifications() {
        notificationCenter.publisher(for: .recommendationsDidApply)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reloadScopedState()
            }
            .store(in: &cancellables)

        notificationCenter.publisher(for: .agentModelsSettingsDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleAgentModelsSettingsDidChange(notification)
            }
            .store(in: &cancellables)
    }

    private func handleAgentModelsSettingsDidChange(_ notification: Notification) {
        let scopeRaw = notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String
        let workspaceID = notification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey] as? UUID
        if scopeRaw == AgentModelsSettingsNotification.Scope.workspace.rawValue,
           workspaceID != self.workspaceID
        {
            return
        }
        reloadScopedState()
    }

    private func reloadScopedState() {
        let next = Self.liveScopedState(
            settingsManager: settingsManager,
            workspaceID: workspaceID
        )
        let nextProfile = next.profile
        isReloadingScopedState = true
        inheritanceMode = next.inheritanceMode
        profileSnapshot = nextProfile
        syncChatWithOracle = nextProfile.syncChatModelWithOracle
        restrictMCPAgentDiscoveryToRoleLabels = nextProfile.restrictMCPAgentDiscoveryToRoleLabels
        isReloadingScopedState = false
        if !isModelGuidanceDraftDirty {
            loadModelGuidanceDraft()
        }
        if !isOracleGuidanceDraftDirty {
            loadOracleGuidanceDraft()
        }
    }

    /// Read-modify-write the selected Agent Models profile — or refuse.
    ///
    /// **Observe live, assign nothing, verify against the cache, then act on one scope — or
    /// reload and refuse.**
    ///
    /// This boundary produced one bug per fix, always the same way: two copies of the same truth
    /// (the notification-fed cache and the store) disagreed, and a write happened anyway.
    /// Mutating the cache lost effort pins written by other surfaces. Mutating the live profile
    /// while writing to the cached `editingScope` copied whole profiles across scopes, because
    /// both setters replace every field. Bounds-checking the cached array while indexing the live
    /// one trapped. Reloading first — the other obvious fix — reassigns the published toggles,
    /// whose `didSet` handlers read the very property they are mutating, so it silently reverts
    /// every toggle edit.
    ///
    /// So divergence is terminal here, not an input to a write. The live scope and profile are
    /// read into locals and compared against the cached pair; only when both agree does the
    /// mutation run, and the write then targets the live-resolved scope. Because the base is
    /// *verified* equal to `profileSnapshot`, every snapshot-derived index, key, count and value
    /// a caller captured is sound by construction — including at call sites not yet written.
    ///
    /// Reading into locals is also what keeps the toggles working: nothing published is assigned
    /// before the closure runs, so a `didSet`-driven mutation still sees the user's new value.
    /// `reloadScopedState()` runs only after the decision — after a write, or instead of one.
    ///
    /// Three ways to restart the bug cycle, all forbidden by this contract:
    /// - retrying a rejected mutation against the refreshed base. "Apply it to whatever is there
    ///   now" is precisely the bug for index- and key-shaped edits;
    /// - introducing an `await` between the live read and the write, reopening the
    ///   time-of-check/time-of-use gap this guard closes;
    /// - adding a whole-profile write path that bypasses this method — which is why the old
    ///   `persistSelectedProfile` was deleted rather than given a scope parameter.
    ///
    /// - Returns: `true` when the live profile edit was accepted. Global UI edits are saved
    ///   off the main actor. Callers with follow-up side effects must gate them on admission.
    @discardableResult
    private func updateSelectedProfile(
        reason: String,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent = .preserveExistingOwnership,
        _ mutation: (inout AgentModelsSettingsProfile) -> Void
    ) -> Bool {
        let live = Self.liveScopedState(
            settingsManager: settingsManager,
            workspaceID: workspaceID
        )
        let liveScope = AgentModelsEditingScope.resolve(
            workspaceID: workspaceID,
            inheritanceMode: live.inheritanceMode
        )

        let scopeChanged = liveScope != editingScope
        let profileChanged = live.profile != profileSnapshot
        guard !scopeChanged, !profileChanged else {
            // Rejection has to be observable, or "silent wrong write" simply becomes "silent
            // dropped click" and the next person weakens a precondition to fix the symptom.
            Self.logger.notice(
                """
                Rejected stale Agent Models edit \(reason, privacy: .public): \
                scopeChanged=\(scopeChanged, privacy: .public) \
                profileChanged=\(profileChanged, privacy: .public)
                """
            )
            reloadScopedState()
            return false
        }

        var profile = live.profile
        mutation(&profile)

        switch liveScope {
        case .global:
            guard settingsManager.globalSettingsStore.setGlobalAgentModelsProfileWithDeferredSave(
                profile,
                contextBuilderWriteIntent: contextBuilderWriteIntent
            ) else { return false }
        case let .workspace(workspaceID):
            guard settingsManager.globalSettingsStore.setWorkspaceAgentModelsProfileWithDeferredSave(workspaceID: workspaceID, profile: profile) else { return false }
        }
        reloadScopedState()
        return true
    }

    private func displayName(forChatModelRaw raw: String?, fallback: String) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        return AIModel.fromModelName(raw)?.displayName ?? raw
    }
}
