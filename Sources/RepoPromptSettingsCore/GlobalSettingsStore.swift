import Combine
import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptShared

// MARK: - Codex Hook Approval Settings

package protocol CodexHookApprovalSettingsProviding: Sendable {
    func codexHookApprovalStrictModeEnabled(workspaceID: UUID?) -> Bool
}

// MARK: - Any-Thread Agent Session Settings Snapshot

/// Immutable, any-thread snapshot of all global settings consumed by agent sessions,
/// providers, and link runtimes. Updated synchronously under lock whenever `GlobalSettingsStore`
/// loads or mutates backing preferences.
// swiftformat:disable:next redundantSendable
package struct AgentSessionSettingsSnapshot: Equatable, Sendable {
    // swiftformat:disable:next redundantSendable
    package struct WorktreeVisualIdentitySnapshot: Equatable, Sendable {
        package let label: String?
        package let colorHex: String
        package let iconName: String
        package let markerStyleRaw: String
        package let updatedAt: Date?

        package init(_ identity: WorktreeVisualIdentity) {
            label = identity.label
            colorHex = identity.colorHex
            iconName = identity.iconName
            markerStyleRaw = identity.markerStyle.rawValue
            updatedAt = identity.updatedAt
        }

        package var identity: WorktreeVisualIdentity {
            WorktreeVisualIdentity(
                label: label,
                colorHex: colorHex,
                iconName: iconName,
                markerStyle: WorktreeVisualMarkerStyle(rawValue: markerStyleRaw) ?? WorktreeVisualIdentity.defaultMarkerStyle,
                updatedAt: updatedAt
            )
        }
    }

    // swiftformat:disable:next redundantSendable
    package struct ModelParameterPinSnapshot: Equatable, Sendable {
        package let providerIDRaw: String
        package let baseModelRaw: String
        package let kindRaw: String
        package let configID: String
        package let valueRaw: String

        package init(_ selection: ACPModelParameterSelection) {
            providerIDRaw = selection.providerID.rawValue
            baseModelRaw = selection.baseModelRaw
            kindRaw = selection.kind.rawValue
            configID = selection.configID
            valueRaw = selection.valueRaw
        }

        package var selection: ACPModelParameterSelection? {
            guard let providerID = ACPProviderID(rawValue: providerIDRaw),
                  let kind = ACPModelParameterKind(rawValue: kindRaw)
            else { return nil }
            return ACPModelParameterSelection(
                providerID: providerID,
                baseModelRaw: baseModelRaw,
                kind: kind,
                configID: configID,
                valueRaw: valueRaw
            )
        }
    }

    // swiftformat:disable:next redundantSendable
    package struct WorkspaceAgentModelsSnapshot: Equatable, Sendable {
        package let restrictMCPAgentDiscoveryToRoleLabels: Bool
        package let mcpAgentRoleOverrides: [String: String]?
        package let mcpAgentRoleModelParameters: [String: [ModelParameterPinSnapshot]]?

        package init(
            restrictMCPAgentDiscoveryToRoleLabels: Bool,
            mcpAgentRoleOverrides: [String: String]?,
            mcpAgentRoleModelParameters: [String: [ModelParameterPinSnapshot]]?
        ) {
            self.restrictMCPAgentDiscoveryToRoleLabels = restrictMCPAgentDiscoveryToRoleLabels
            self.mcpAgentRoleOverrides = mcpAgentRoleOverrides
            self.mcpAgentRoleModelParameters = mcpAgentRoleModelParameters
        }
    }

    /// Stored raw optional Codex booleans (`nil` defers to preference defaults and environment flags).
    package let codexGoalSupportEnabledStored: Bool?
    package let codexComputerUseEnabledStored: Bool?
    package let codexReasoningSummariesEnabledStored: Bool?
    package let codexMemoriesEnabledStored: Bool?
    package let codexAppsEnabledStored: Bool?
    package let codexPluginsEnabledStored: Bool?
    package let codexMCPElicitationEnabledStored: Bool?
    package let codexToolSuggestionsEnabledStored: Bool?

    package let showBuiltInWorkflowCleanupGuidance: Bool
    package let codexHookApprovalStrictModeEnabled: Bool
    package let codexHookApprovalStrictModeWorkspaceOverrides: [String: Bool]
    package let claudeWakeCompactionThresholdPercent: Int
    package let automaticWakesPaused: Bool
    package let automaticLinkTurnLimit: Int
    package let allowsSelfWakeConfigurationStored: Bool?
    package let providerEnvironmentWithheldNames: [String]
    package let providerEnvironmentPassthroughNames: [String: [String]]
    package let subagentDefaultWaitSeconds: Int
    package let agentSessionHandoffInstructions: String
    package let providerConversationCleanupActionRaw: String?
    package let suppressOversightLinkConfirmation: Bool
    package let restrictMCPAgentDiscoveryToRoleLabels: Bool
    package let globalMCPAgentRoleOverrides: [String: String]?
    package let globalMCPAgentRoleModelParameters: [String: [ModelParameterPinSnapshot]]?
    package let workspaceAgentModelsOverrides: [UUID: WorkspaceAgentModelsSnapshot]
    package let contextBuilderQuestionTimeoutSeconds: TimeInterval
    package let worktreeVisualIdentitiesByRepositoryID: [String: [String: WorktreeVisualIdentitySnapshot]]
    package let optionalFeatures: OptionalFeatureSnapshot

    package init(
        codexGoalSupportEnabledStored: Bool? = nil,
        codexComputerUseEnabledStored: Bool? = nil,
        codexReasoningSummariesEnabledStored: Bool? = nil,
        codexMemoriesEnabledStored: Bool? = nil,
        codexAppsEnabledStored: Bool? = nil,
        codexPluginsEnabledStored: Bool? = nil,
        codexMCPElicitationEnabledStored: Bool? = nil,
        codexToolSuggestionsEnabledStored: Bool? = nil,
        showBuiltInWorkflowCleanupGuidance: Bool = true,
        codexHookApprovalStrictModeEnabled: Bool = false,
        codexHookApprovalStrictModeWorkspaceOverrides: [String: Bool] = [:],
        claudeWakeCompactionThresholdPercent: Int = 80,
        automaticWakesPaused: Bool = false,
        automaticLinkTurnLimit: Int = 0,
        allowsSelfWakeConfigurationStored: Bool? = nil,
        providerEnvironmentWithheldNames: [String] = [],
        providerEnvironmentPassthroughNames: [String: [String]] = [:],
        subagentDefaultWaitSeconds: Int = MCPTimeoutPolicy.resolvedSubagentDefaultWaitSeconds(nil),
        agentSessionHandoffInstructions: String = "",
        providerConversationCleanupActionRaw: String? = nil,
        suppressOversightLinkConfirmation: Bool = false,
        restrictMCPAgentDiscoveryToRoleLabels: Bool = false,
        globalMCPAgentRoleOverrides: [String: String]? = nil,
        globalMCPAgentRoleModelParameters: [String: [ModelParameterPinSnapshot]]? = nil,
        workspaceAgentModelsOverrides: [UUID: WorkspaceAgentModelsSnapshot] = [:],
        contextBuilderQuestionTimeoutSeconds: TimeInterval = ContextBuilderDefaults.questionTimeoutSeconds,
        worktreeVisualIdentitiesByRepositoryID: [String: [String: WorktreeVisualIdentitySnapshot]] = [:],
        optionalFeatures: OptionalFeatureSnapshot = OptionalFeatureSnapshot()
    ) {
        self.codexGoalSupportEnabledStored = codexGoalSupportEnabledStored
        self.codexComputerUseEnabledStored = codexComputerUseEnabledStored
        self.codexReasoningSummariesEnabledStored = codexReasoningSummariesEnabledStored
        self.codexMemoriesEnabledStored = codexMemoriesEnabledStored
        self.codexAppsEnabledStored = codexAppsEnabledStored
        self.codexPluginsEnabledStored = codexPluginsEnabledStored
        self.codexMCPElicitationEnabledStored = codexMCPElicitationEnabledStored
        self.codexToolSuggestionsEnabledStored = codexToolSuggestionsEnabledStored
        self.showBuiltInWorkflowCleanupGuidance = showBuiltInWorkflowCleanupGuidance
        self.codexHookApprovalStrictModeEnabled = codexHookApprovalStrictModeEnabled
        self.codexHookApprovalStrictModeWorkspaceOverrides = codexHookApprovalStrictModeWorkspaceOverrides
        self.claudeWakeCompactionThresholdPercent = claudeWakeCompactionThresholdPercent
        self.automaticWakesPaused = automaticWakesPaused
        self.automaticLinkTurnLimit = automaticLinkTurnLimit
        self.allowsSelfWakeConfigurationStored = allowsSelfWakeConfigurationStored
        self.providerEnvironmentWithheldNames = providerEnvironmentWithheldNames
        self.providerEnvironmentPassthroughNames = providerEnvironmentPassthroughNames
        self.subagentDefaultWaitSeconds = subagentDefaultWaitSeconds
        self.agentSessionHandoffInstructions = agentSessionHandoffInstructions
        self.providerConversationCleanupActionRaw = providerConversationCleanupActionRaw
        self.suppressOversightLinkConfirmation = suppressOversightLinkConfirmation
        self.restrictMCPAgentDiscoveryToRoleLabels = restrictMCPAgentDiscoveryToRoleLabels
        self.globalMCPAgentRoleOverrides = globalMCPAgentRoleOverrides
        self.globalMCPAgentRoleModelParameters = globalMCPAgentRoleModelParameters
        self.workspaceAgentModelsOverrides = workspaceAgentModelsOverrides
        self.contextBuilderQuestionTimeoutSeconds = contextBuilderQuestionTimeoutSeconds
        self.worktreeVisualIdentitiesByRepositoryID = worktreeVisualIdentitiesByRepositoryID
        self.optionalFeatures = optionalFeatures
    }

    package func codexHookApprovalStrictModeWorkspaceOverride(workspaceID: UUID) -> Bool? {
        codexHookApprovalStrictModeWorkspaceOverrides[workspaceID.uuidString]
    }

    package func codexHookApprovalStrictModeEnabled(workspaceID: UUID?) -> Bool {
        if let workspaceID, let override = codexHookApprovalStrictModeWorkspaceOverride(workspaceID: workspaceID) {
            return override
        }
        return codexHookApprovalStrictModeEnabled
    }

    package func allowsSelfWakeConfiguration(for identity: MCPFilesystemIdentity = .current) -> Bool {
        allowsSelfWakeConfigurationStored ?? identity.allowsSelfWakeConfigurationByDefault
    }

    package func providerEnvironmentPassthroughNames(for provider: String) -> [String] {
        providerEnvironmentPassthroughNames[provider] ?? []
    }

    package func providerEnvironmentRemovedNames(for provider: String) -> Set<String> {
        Set(providerEnvironmentWithheldNames).subtracting(providerEnvironmentPassthroughNames(for: provider))
    }

    package func restrictMCPAgentDiscoveryToRoleLabels(workspaceID: UUID?) -> Bool {
        if let workspaceID, let override = workspaceAgentModelsOverrides[workspaceID] {
            return override.restrictMCPAgentDiscoveryToRoleLabels
        }
        return restrictMCPAgentDiscoveryToRoleLabels
    }

    package func mcpAgentRoleOverrides(workspaceID: UUID?) -> [String: String]? {
        if let workspaceID, let override = workspaceAgentModelsOverrides[workspaceID] {
            return override.mcpAgentRoleOverrides
        }
        return globalMCPAgentRoleOverrides
    }

    package func mcpAgentRoleModelParameters(workspaceID: UUID?) -> [String: [ACPModelParameterSelection]]? {
        let pins: [String: [ModelParameterPinSnapshot]]? =
            if let workspaceID, let override = workspaceAgentModelsOverrides[workspaceID] {
                override.mcpAgentRoleModelParameters
            } else {
                globalMCPAgentRoleModelParameters
            }
        guard let pins else { return nil }
        let decoded = pins.compactMapValues { bucket -> [ACPModelParameterSelection]? in
            let selections = bucket.compactMap(\.selection)
            return selections.isEmpty ? nil : selections
        }
        return decoded.isEmpty ? nil : decoded
    }

    package func worktreeVisualIdentity(repositoryID: String, worktreeID: String) -> WorktreeVisualIdentity? {
        let normalizedRepo = Self.normalizedWorktreeIdentityKey(repositoryID)
        let normalizedWorktree = Self.normalizedWorktreeIdentityKey(worktreeID)
        guard !normalizedRepo.isEmpty, !normalizedWorktree.isEmpty else { return nil }
        return worktreeVisualIdentitiesByRepositoryID[normalizedRepo]?[normalizedWorktree]?.identity
    }

    package func resolvedWorktreeVisualIdentity(
        repositoryID: String,
        worktreeID: String,
        fallbackLabel: String? = nil,
        fallbackIconName: String? = nil,
        fallbackMarkerStyle: WorktreeVisualMarkerStyle? = nil
    ) -> WorktreeVisualIdentity {
        worktreeVisualIdentity(repositoryID: repositoryID, worktreeID: worktreeID)
            ?? WorktreeVisualIdentity(
                label: Self.normalizedWorktreeOptionalValue(fallbackLabel),
                colorHex: Self.deterministicWorktreeColorHex(repositoryID: repositoryID, worktreeID: worktreeID),
                iconName: Self.normalizedWorktreeOptionalValue(fallbackIconName) ?? WorktreeVisualIdentity.defaultIconName,
                markerStyle: fallbackMarkerStyle ?? WorktreeVisualIdentity.defaultMarkerStyle,
                updatedAt: nil
            )
    }

    fileprivate static func normalizedWorktreeIdentityKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    fileprivate static func normalizedWorktreeOptionalValue(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    fileprivate static func deterministicWorktreeColorHex(repositoryID: String, worktreeID: String) -> String {
        let palette = [
            "#2563EB", "#7C3AED", "#DB2777", "#DC2626", "#EA580C", "#CA8A04",
            "#16A34A", "#059669", "#0891B2", "#4F46E5", "#9333EA", "#C026D3"
        ]
        let seed = "\(repositoryID)\u{0}\(worktreeID)"
        let hash = seed.unicodeScalars.reduce(UInt64(14_695_981_039_346_656_037)) { result, scalar in
            (result ^ UInt64(scalar.value)).multipliedReportingOverflow(by: 1_099_511_628_211).partialValue
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

// MARK: - Global Settings Store (Persistent)

/// This is the single source of truth for workspace default settings.
/// Primary persistence is the Application Support JSON document at
/// `~/Library/Application Support/RepoPrompt CE/Settings/globalSettings.json`.
/// Windows use WindowSettingsManager to maintain local overlays.
@MainActor
package class GlobalSettingsStore: ObservableObject, CodexHookApprovalSettingsProviding {
    package static let shared: GlobalSettingsStore = {
        let store = GlobalSettingsStore(
            optionalFeaturesLock: sharedOptionalFeaturesLock,
            sessionSettingsLock: sharedSessionSettingsLock,
            useSharedAutomaticWakeObservers: true
        )
        if SettingsProcessEnvironment.isUnitTestProcess {
            // A test process always has a new profile, but most suites expect every provider.
            store.setFeatures(Dictionary(uniqueKeysWithValues: OptionalFeature.allCases.filter(\.isProvider).map { ($0, true) }))
        }
        return store
    }()

    /// App composition installs a synchronous adapter before settings-driven feature work.
    /// Events are emitted at the original memory/write boundary, including commit=false.
    package static var applicationEventHandler: (@MainActor (GlobalSettingsEvent, GlobalSettingsStore) -> Void)?
    package var eventHandler: (@MainActor (GlobalSettingsEvent, GlobalSettingsStore) -> Void)?

    private func emit(_ event: GlobalSettingsEvent) {
        (eventHandler ?? Self.applicationEventHandler)?(event, self)
    }

    private static let defaultUserDefaults: UserDefaults = {
        if SettingsProcessEnvironment.isUnitTestProcess {
            return UserDefaults(suiteName: "RepoPromptCE.unit-settings.\(UUID().uuidString)")!
        }
        return .standard
    }()

    package nonisolated(unsafe) let defaults: UserDefaults
    private let persistence: GlobalSettingsPersistence
    private var pendingProfileSave: (id: UUID, hasPendingStartupMigration: Bool)?
    private var acceptsDeferredProfileSaves = true
    private let invalidAgentModelsProfileAssertion: @Sendable (String) -> Void

    @Published package private(set) var copySettings: [UUID: CopyGlobalSettings] = [:] {
        didSet { valuesLock.withLockUnchecked { $0.copy = copySettings } }
    }

    @Published package private(set) var chatSettings: [UUID: ChatGlobalSettings] = [:]
    @Published package private(set) var agentModelsSettingsByWorkspaceID: [UUID: WorkspaceAgentModelsSettings] = [:] {
        didSet { refreshSessionSettings() }
    }

    /// Non-nil when the on-disk settings file is blocked (unreadable or a newer schema).
    /// UI surfaces this when the store cannot safely repair the document automatically.
    @Published package private(set) var persistenceBlockReason: GlobalSettingsPersistenceBlockReason? {
        didSet { reconcilePersistenceBlockDismissal() }
    }

    /// True when a failed startup migration must be retried through the raw-preserving
    /// transaction instead of the ordinary typed save path.
    package var isPendingPreservingMigrationRetry: Bool {
        pendingProfileSave?.hasPendingStartupMigration ?? persistence.fileStore.hasPendingStartupMigration
    }

    @Published package private(set) var sessionDismissedPersistenceBlockReason: GlobalSettingsPersistenceBlockReason?

    /// What every getter that needs no main actor reads. Follows each change in the same turn.
    package struct Values {
        package fileprivate(set) var scalars = GlobalScalarPreferences()
        package fileprivate(set) var defaults = GlobalDefaults()
        package fileprivate(set) var copy: [UUID: CopyGlobalSettings] = [:]
    }

    private nonisolated let valuesLock = OSAllocatedUnfairLock(uncheckedState: Values())
    package nonisolated var values: Values {
        valuesLock.withLockUnchecked { $0 }
    }

    package var globalDefaults = GlobalDefaults(discoverAgentRaw: nil, discoverModelsByAgent: nil) {
        didSet {
            valuesLock.withLockUnchecked { $0.defaults = globalDefaults }
            refreshSessionSettings()
        }
    }

    private struct AutomaticWakeObservers {
        var pause: [UUID: @Sendable (Bool) -> Void] = [:]
        var turnLimit: [UUID: @Sendable (Int) -> Void] = [:]
    }

    private nonisolated static let sharedAutomaticWakeObserversLock = OSAllocatedUnfairLock(initialState: AutomaticWakeObservers())
    private nonisolated let automaticWakeObserversLock: OSAllocatedUnfairLock<AutomaticWakeObservers>

    package nonisolated static func addSharedAutomaticWakePauseObserver(_ handler: @escaping @Sendable (Bool) -> Void) -> AnyCancellable {
        let id = UUID()
        sharedAutomaticWakeObserversLock.withLock { $0.pause[id] = handler }
        return AnyCancellable { sharedAutomaticWakeObserversLock.withLock { _ = $0.pause.removeValue(forKey: id) } }
    }

    package nonisolated static func addSharedAutomaticLinkTurnLimitObserver(_ handler: @escaping @Sendable (Int) -> Void) -> AnyCancellable {
        let id = UUID()
        sharedAutomaticWakeObserversLock.withLock { $0.turnLimit[id] = handler }
        return AnyCancellable { sharedAutomaticWakeObserversLock.withLock { _ = $0.turnLimit.removeValue(forKey: id) } }
    }

    private let automaticWakePauseSubject = PassthroughSubject<Bool, Never>()
    package var automaticWakePauseChanges: AnyPublisher<Bool, Never> {
        automaticWakePauseSubject.eraseToAnyPublisher()
    }

    private let automaticLinkTurnLimitSubject = PassthroughSubject<Int, Never>()
    package var automaticLinkTurnLimitChanges: AnyPublisher<Int, Never> {
        automaticLinkTurnLimitSubject.eraseToAnyPublisher()
    }

    private let optionalToolbarButtonsSubject = PassthroughSubject<Set<OptionalToolbarButton>, Never>()
    package private(set) lazy var optionalToolbarButtonChanges = optionalToolbarButtonsSubject.eraseToAnyPublisher()

    private let optionalFeaturesLock: OSAllocatedUnfairLock<OptionalFeatureSnapshot>
    private let sessionSettingsLock: OSAllocatedUnfairLock<AgentSessionSettingsSnapshot>
    private let optionalFeaturesSubject = PassthroughSubject<OptionalFeatureSnapshot, Never>()
    package private(set) lazy var optionalFeatureChanges = optionalFeaturesSubject.eraseToAnyPublisher()

    package var scalarPreferences = GlobalScalarPreferences() {
        didSet {
            valuesLock.withLockUnchecked { $0.scalars = scalarPreferences }
            refreshOptionalFeatures()
            refreshSessionSettings()
            let paused = automaticWakesPaused()
            if paused != (oldValue.agentMode?.automaticWakesPaused ?? false) {
                automaticWakePauseSubject.send(paused)
                let observers = automaticWakeObserversLock.withLock { Array($0.pause.values) }
                for observer in observers {
                    observer(paused)
                }
            }
            let turnLimit = automaticLinkTurnLimit()
            if turnLimit != Self.normalizedAutomaticLinkTurnLimit(oldValue.agentMode?.automaticLinkTurnLimit) {
                automaticLinkTurnLimitSubject.send(turnLimit)
                let observers = automaticWakeObserversLock.withLock { Array($0.turnLimit.values) }
                for observer in observers {
                    observer(turnLimit)
                }
            }
            guard scalarPreferences.ui != oldValue.ui else { return }
            let shown = shownOptionalToolbarButtons
            if shown != Self.shownOptionalToolbarButtons(in: oldValue) {
                optionalToolbarButtonsSubject.send(shown)
            }
        }
    }

    private nonisolated static let defaultAppearanceModeRaw = "System"
    private nonisolated static let defaultFilePathDisplayOptionRaw = "Full"
    private nonisolated static let defaultSelectedFilesSortMethodRaw = "nameAscending"
    private static let defaultFileEditFormatRaw = "Diff"
    private static let defaultComplexEditStrategyRaw = "Sequential split"
    private static let settingsWriteDiagnosticsLimit = 80

    private var settingsWriteDiagnostics: [GlobalSettingsWriteDiagnostic] = []

    package init(
        defaults: UserDefaults? = nil,
        fileStore: GlobalSettingsFileStoring = GlobalSettingsFileStore(),
        optionalFeaturesLock: OSAllocatedUnfairLock<OptionalFeatureSnapshot> = .init(initialState: .init()),
        sessionSettingsLock: OSAllocatedUnfairLock<AgentSessionSettingsSnapshot> = .init(initialState: .init()),
        invalidAgentModelsProfileAssertion: @escaping @Sendable (String) -> Void = { assertionFailure($0) },
        useSharedAutomaticWakeObservers: Bool = false
    ) {
        self.defaults = defaults ?? Self.defaultUserDefaults
        self.optionalFeaturesLock = optionalFeaturesLock
        self.sessionSettingsLock = sessionSettingsLock
        automaticWakeObserversLock = useSharedAutomaticWakeObservers
            ? Self.sharedAutomaticWakeObserversLock
            : .init(initialState: .init())
        persistence = GlobalSettingsPersistence(fileStore: fileStore)
        self.invalidAgentModelsProfileAssertion = invalidAgentModelsProfileAssertion
        load()
        reconcilePersistenceBlockDismissal()
    }

    package func reloadFontScaleBodySizeFromDisk(normalize: (Double) -> Double) -> Double? {
        let fileStore = persistence.fileStore
        do {
            let document = try fileStore.readSnapshot()
            guard let diskRawValue = document?.scalarPreferences?.ui?.fontScaleBodySize else {
                return nil
            }
            let normalized = normalize(diskRawValue)
            var preferences = scalarPreferences
            var uiSettings = preferences.ui ?? GlobalScalarPreferences.UISettings()
            uiSettings.fontScaleBodySize = normalized
            preferences.ui = uiSettings
            guard preferences != scalarPreferences else {
                return normalized
            }

            objectWillChange.send()
            scalarPreferences = preferences
            return normalized
        } catch {
            print("⚠️ Failed to reload font scale from global settings JSON at \(fileStore.fileURL.path): \(error)")
            return nil
        }
    }

    package func recentSettingsWriteDiagnostics() -> [GlobalSettingsWriteDiagnostic] {
        settingsWriteDiagnostics
    }

    package func dismissCurrentPersistenceBlockForSession() {
        sessionDismissedPersistenceBlockReason = persistenceBlockReason
    }

    package var isCurrentPersistenceBlockDismissedForSession: Bool {
        guard let persistenceBlockReason else { return false }
        return sessionDismissedPersistenceBlockReason == persistenceBlockReason
    }

    private func reconcilePersistenceBlockDismissal() {
        guard let persistenceBlockReason else {
            sessionDismissedPersistenceBlockReason = nil
            return
        }
        if sessionDismissedPersistenceBlockReason != persistenceBlockReason {
            sessionDismissedPersistenceBlockReason = nil
        }
    }

    package func recordSettingsWriteDiagnostic(
        key: String,
        oldValue: String?,
        newValue: String?,
        commit: Bool,
        markUserDefined: Bool? = nil,
        reason: String?,
        fileID: StaticString,
        line: UInt,
        function: StaticString
    ) {
        let fallbackReason = "\(function)"
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let diagnostic = GlobalSettingsWriteDiagnostic(
            timestamp: Date(),
            key: key,
            oldValue: oldValue,
            newValue: newValue,
            commit: commit,
            markUserDefined: markUserDefined,
            reason: trimmedReason?.isEmpty == false ? trimmedReason! : fallbackReason,
            caller: "\(fileID):\(line) \(function)"
        )
        settingsWriteDiagnostics.append(diagnostic)
        if settingsWriteDiagnostics.count > Self.settingsWriteDiagnosticsLimit {
            settingsWriteDiagnostics.removeFirst(settingsWriteDiagnostics.count - Self.settingsWriteDiagnosticsLimit)
        }
    }

    // MARK: - Access Methods

    package func copySettings(for workspaceID: UUID) -> CopyGlobalSettings {
        if let existing = copySettings[workspaceID] {
            return existing
        }
        // Create default settings for new workspace
        let newSettings = CopyGlobalSettings(workspaceID: workspaceID)
        copySettings[workspaceID] = newSettings
        save()
        return newSettings
    }

    package func chatSettings(for workspaceID: UUID) -> ChatGlobalSettings {
        chatSettingsResult(for: workspaceID).settings
    }

    /// Returns chat settings for a workspace, along with whether they were newly created.
    /// Use this when you need to know if this is a brand new workspace (for auto-apply).
    package func chatSettingsResult(for workspaceID: UUID) -> (settings: ChatGlobalSettings, isNew: Bool) {
        if let existing = chatSettings[workspaceID] {
            return (existing, false)
        }
        // Create default settings for new workspace
        let newSettings = ChatGlobalSettings(workspaceID: workspaceID)
        chatSettings[workspaceID] = newSettings
        save()
        return (newSettings, true)
    }

    package func updateCopySettings(_ settings: CopyGlobalSettings) {
        copySettings[settings.workspaceID] = settings
        save()
    }

    package func updateCopySettings(_ settings: CopyGlobalSettings, commit: Bool) {
        copySettings[settings.workspaceID] = settings
        if commit {
            save()
        }
    }

    package func updateChatSettings(_ settings: ChatGlobalSettings) {
        chatSettings[settings.workspaceID] = settings
        // NOTE: We no longer sync workspace Context Builder agent/model to global defaults here.
        // Global Context Builder settings are now the single source of truth, updated only via
        // setGlobalContextBuilderAgentSelection() when the user explicitly changes them.
        save()
    }

    package func updateChatSettings(_ settings: ChatGlobalSettings, commit: Bool) {
        chatSettings[settings.workspaceID] = settings
        // NOTE: We no longer sync workspace Context Builder agent/model to global defaults here.
        // Global Context Builder settings are now the single source of truth.
        if commit {
            save()
        }
    }

    // MARK: - Scoped Agent Models Settings

    package nonisolated func globalAgentModelsProfile() -> AgentModelsSettingsProfile {
        let values = values
        return AgentModelsSettingsProfile(
            planningModelRaw: values.scalars.modelSelection?.planningModel,
            modelGuidance: values.scalars.modelSelection?.modelGuidance,
            additionalOracleModelRaws: values.scalars.modelSelection?.additionalOracleModels ?? [],
            oracleReconciliationGuidance: values.scalars.modelSelection?.oracleReconciliationGuidance,
            agentRepromptGuidance: values.scalars.modelSelection?.agentRepromptGuidance,
            agentRepromptModelRaw: values.scalars.modelSelection?.agentRepromptModelRaw,
            agentRepromptMode: values.scalars.modelSelection?.agentRepromptMode,
            agentRepromptIncludesRecentChat: values.scalars.modelSelection?.agentRepromptIncludesRecentChat,
            preferredComposeModelRaw: values.scalars.modelSelection?.preferredComposeModel,
            syncChatModelWithOracle: resolvedSyncChatModelWithOracleFromCurrentPreferences(),
            contextBuilderAgentRaw: values.defaults.discoverAgentRaw,
            contextBuilderModelsByAgent: values.defaults.discoverModelsByAgent,
            mcpAgentRoleOverrides: values.defaults.mcpAgentRoleOverrides,
            restrictMCPAgentDiscoveryToRoleLabels: restrictMCPAgentDiscoveryToRoleLabels(),
            mcpAgentRoleModelParameters: values.defaults.mcpAgentRoleModelParameters,
            contextBuilderModelParametersByAgent: values.defaults.contextBuilderModelParametersByAgent
        )
    }

    package func setGlobalAgentModelsProfile(
        _ profile: AgentModelsSettingsProfile,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent
    ) {
        updateGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: contextBuilderWriteIntent)
        objectWillChange.send()
        save()
        postAgentModelsSettingsDidChange(scope: .global)
    }

    /// Applies a UI edit immediately and submits its snapshot for ordered persistence.
    /// The return value reports admission of the live edit. Disk failures surface through
    /// `persistenceBlockReason` when the save completes.
    package func setGlobalAgentModelsProfileWithDeferredSave(
        _ profile: AgentModelsSettingsProfile,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent
    ) -> Bool {
        guard acceptsDeferredProfileSaves else { return false }
        updateGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: contextBuilderWriteIntent)
        enqueueProfileSave(scope: .global)
        return true
    }

    private func enqueueProfileSave(scope: AgentModelsEditingScope) {
        let id = UUID()
        pendingProfileSave = (id, isPendingPreservingMigrationRetry)
        persistence.enqueueSave(makeDocument()) { [weak self] blockReason in
            self?.completeProfileSave(id: id, blockReason: blockReason)
        }
        objectWillChange.send()
        postAgentModelsSettingsDidChange(scope: scope)
    }

    private func updateGlobalAgentModelsProfile(
        _ profile: AgentModelsSettingsProfile,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent
    ) {
        let oldProfile = globalAgentModelsProfile()
        let normalized = normalizedAgentModelsProfile(profile)
        var modelSelection = scalarPreferences.modelSelection ?? GlobalScalarPreferences.ModelSelectionSettings()
        modelSelection.planningModel = normalized.planningModelRaw
        modelSelection.modelGuidance = normalized.modelGuidance
        modelSelection.additionalOracleModels = normalized.additionalOracleModelRaws.isEmpty
            ? nil
            : normalized.additionalOracleModelRaws
        modelSelection.oracleReconciliationGuidance = normalized.oracleReconciliationGuidance
        modelSelection.agentRepromptGuidance = normalized.agentRepromptGuidance
        modelSelection.agentRepromptModelRaw = normalized.agentRepromptModelRaw
        modelSelection.agentRepromptMode = normalized.agentRepromptMode
        modelSelection.agentRepromptIncludesRecentChat = normalized.agentRepromptIncludesRecentChat
        modelSelection.preferredComposeModel = normalized.preferredComposeModelRaw
        modelSelection.syncChatModelWithOracle = normalized.syncChatModelWithOracle
        scalarPreferences.modelSelection = modelSelection

        var agentMode = scalarPreferences.agentMode ?? GlobalScalarPreferences.AgentModeSettings()
        agentMode.restrictMCPAgentDiscoveryToRoleLabels = normalized.restrictMCPAgentDiscoveryToRoleLabels
        scalarPreferences.agentMode = agentMode

        // One assignment, so a reader on another thread never sees the new agent with the old models.
        var defaults = globalDefaults
        defaults.discoverAgentRaw = normalized.contextBuilderAgentRaw
        defaults.discoverModelsByAgent = normalized.contextBuilderModelsByAgent
        defaults.mcpAgentRoleOverrides = normalized.mcpAgentRoleOverrides
        defaults.mcpAgentRoleModelParameters = normalized.mcpAgentRoleModelParameters
        defaults.contextBuilderModelParametersByAgent = normalized.contextBuilderModelParametersByAgent
        switch contextBuilderWriteIntent {
        case .preserveExistingOwnership:
            break
        case .userInitiated:
            defaults.didUserSetDiscoverAgentDefaults = true
        }
        globalDefaults = defaults

        recordAgentModelsProfileWriteDiagnostic(
            scope: .global,
            workspaceID: nil,
            oldProfile: oldProfile,
            newProfile: normalized,
            attemptedProfile: profile
        )
    }

    package func workspaceAgentModelsSettings(for workspaceID: UUID) -> WorkspaceAgentModelsSettings {
        agentModelsSettingsByWorkspaceID[workspaceID] ?? WorkspaceAgentModelsSettings()
    }

    package func setWorkspaceAgentModelsInheritanceMode(
        workspaceID: UUID,
        mode: AgentModelsInheritanceMode
    ) {
        var settings = agentModelsSettingsByWorkspaceID[workspaceID] ?? WorkspaceAgentModelsSettings()
        let oldProfile = settings.profile
        settings.inheritanceMode = mode
        if mode == .useWorkspaceOverrides, settings.profile == nil {
            settings.profile = globalAgentModelsProfile()
        }
        agentModelsSettingsByWorkspaceID[workspaceID] = settings
        if oldProfile != settings.profile, let newProfile = settings.profile {
            recordAgentModelsProfileWriteDiagnostic(
                scope: .workspace,
                workspaceID: workspaceID,
                oldProfile: oldProfile,
                newProfile: newProfile
            )
        }
        save()
        postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
    }

    package func workspaceAgentModelsProfile(for workspaceID: UUID) -> AgentModelsSettingsProfile? {
        agentModelsSettingsByWorkspaceID[workspaceID]?.profile
    }

    package func setWorkspaceAgentModelsProfile(
        workspaceID: UUID,
        profile: AgentModelsSettingsProfile
    ) {
        updateWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: profile)
        save()
        postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
    }

    package func setWorkspaceAgentModelsProfileWithDeferredSave(workspaceID: UUID, profile: AgentModelsSettingsProfile) -> Bool {
        guard acceptsDeferredProfileSaves else { return false }
        updateWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: profile)
        enqueueProfileSave(scope: .workspace(workspaceID))
        return true
    }

    private func updateWorkspaceAgentModelsProfile(workspaceID: UUID, profile: AgentModelsSettingsProfile) {
        let existing = agentModelsSettingsByWorkspaceID[workspaceID]
        let oldProfile = existing?.profile
        let normalized = normalizedAgentModelsProfile(profile)
        let settings = WorkspaceAgentModelsSettings(
            inheritanceMode: existing?.inheritanceMode ?? .useWorkspaceOverrides,
            profile: normalized,
            agentRepromptEnabled: existing?.agentRepromptEnabled
        )
        agentModelsSettingsByWorkspaceID[workspaceID] = settings
        recordAgentModelsProfileWriteDiagnostic(
            scope: .workspace,
            workspaceID: workspaceID,
            oldProfile: oldProfile,
            newProfile: normalized,
            attemptedProfile: profile
        )
    }

    package func effectiveAgentModelsProfile(workspaceID: UUID?) -> AgentModelsSettingsProfile {
        guard let workspaceID else { return globalAgentModelsProfile() }
        let settings = workspaceAgentModelsSettings(for: workspaceID)
        guard settings.inheritanceMode == .useWorkspaceOverrides,
              let profile = settings.profile
        else {
            return globalAgentModelsProfile()
        }
        return normalizedAgentModelsProfile(profile)
    }

    /// Removes hidden OpenAI service-tier wrappers from every Agent Models profile
    /// in one durable transaction. Notifications are synchronous and emitted only
    /// after the complete state has been installed and saved.
    package func normalizeDisabledOpenAIServiceTierVariants(normalizeModelRaw: (String) -> String) {
        func normalized(_ raw: String?) -> String? {
            guard let raw else { return nil }
            return normalizeModelRaw(raw)
        }

        func normalizedTieredRoleOverrides(_ overrides: [String: String]?) -> [String: String]? {
            overrides?.mapValues { raw in
                guard let selection = AgentModelSelectionID.parse(raw) else { return raw }
                let modelRaw = normalizeModelRaw(selection.modelRaw)
                guard modelRaw != selection.modelRaw,
                      !modelRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else {
                    return raw
                }
                return AgentModelSelectionID(agentRaw: selection.agentRaw, modelRaw: modelRaw).rawValue
            }
        }

        var globalChanged = false
        var modelSelection = scalarPreferences.modelSelection ?? GlobalScalarPreferences.ModelSelectionSettings()
        let planning = normalized(modelSelection.planningModel)
        let additional = modelSelection.additionalOracleModels?.compactMap(normalized)
        let compose = normalized(modelSelection.preferredComposeModel)
        if planning != modelSelection.planningModel
            || additional != modelSelection.additionalOracleModels
            || compose != modelSelection.preferredComposeModel
        {
            modelSelection.planningModel = planning
            modelSelection.additionalOracleModels = additional?.isEmpty == false ? additional : nil
            modelSelection.preferredComposeModel = compose
            scalarPreferences.modelSelection = modelSelection
            globalChanged = true
        }
        if let models = globalDefaults.discoverModelsByAgent {
            let next = models.mapValues { normalizeModelRaw($0) }
            if next != models {
                globalDefaults.discoverModelsByAgent = next
                globalChanged = true
            }
        }
        let roleOverrides = normalizedTieredRoleOverrides(globalDefaults.mcpAgentRoleOverrides)
        if roleOverrides != globalDefaults.mcpAgentRoleOverrides {
            globalDefaults.mcpAgentRoleOverrides = roleOverrides
            globalChanged = true
        }

        var changedWorkspaceIDs: [UUID] = []
        for workspaceID in agentModelsSettingsByWorkspaceID.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard var settings = agentModelsSettingsByWorkspaceID[workspaceID], var profile = settings.profile else { continue }
            let old = profile
            profile.planningModelRaw = normalized(profile.planningModelRaw)
            profile.additionalOracleModelRaws = profile.additionalOracleModelRaws.compactMap(normalized)
            profile.preferredComposeModelRaw = normalized(profile.preferredComposeModelRaw)
            if let models = profile.contextBuilderModelsByAgent {
                profile.contextBuilderModelsByAgent = models.mapValues { normalizeModelRaw($0) }
            }
            profile.mcpAgentRoleOverrides = normalizedTieredRoleOverrides(profile.mcpAgentRoleOverrides)
            guard profile != old else { continue }
            settings.profile = profile
            agentModelsSettingsByWorkspaceID[workspaceID] = settings
            changedWorkspaceIDs.append(workspaceID)
        }

        let legacyKey = "contextBuilderModel"
        if let raw = defaults.string(forKey: legacyKey) {
            let next = normalizeModelRaw(raw)
            if next != raw {
                defaults.set(next, forKey: legacyKey)
            }
        }

        guard globalChanged || !changedWorkspaceIDs.isEmpty else { return }
        objectWillChange.send()
        save()
        if globalChanged {
            postAgentModelsSettingsDidChange(scope: .global)
        }
        for workspaceID in changedWorkspaceIDs {
            postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
        }
    }

    package func setAgentModelsMCPAgentRoleOverrides(
        _ overrides: [String: String]?,
        scope: AgentModelsEditingScope
    ) {
        updateAgentModelsProfile(scope: scope) { profile in
            profile.mcpAgentRoleOverrides = overrides
        }
    }

    /// Atomic Context Builder pin write: persist the displayed agent+model choice and
    /// set/clear that agent's parameter bucket in one profile mutation.
    package func setAgentModelsContextBuilderModelParameter(
        _ selections: [ACPModelParameterSelection]?,
        agentRaw: String?,
        modelRaw: String,
        scope: AgentModelsEditingScope
    ) {
        // The write durably commits the displayed Context Builder agent+model alongside the pin,
        // so it must claim user ownership exactly as the existing Context Builder model setters
        // do. Skip a no-op: a click that changes nothing must not claim ownership.
        let current = agentModelsProfile(for: scope)
        let next = current.replacingContextBuilderModelParameter(
            selections,
            for: agentRaw,
            modelRaw: modelRaw
        )
        guard next != current else { return }
        updateAgentModelsProfile(scope: scope, contextBuilderWriteIntent: .userInitiated) { profile in
            profile = next
        }
    }

    /// Atomic role-pin write: persist the displayed model choice as the role override and
    /// set/clear the role's parameter bucket in one profile mutation, so the two never diverge.
    package func setAgentModelsRoleModelParameter(
        _ selections: [ACPModelParameterSelection]?,
        roleRawValue: String,
        displayedSelectionID: AgentModelSelectionID,
        scope: AgentModelsEditingScope
    ) {
        // Skip a no-op, matching the Context Builder setter. Now that clearing is scoped to the
        // displayed model, re-picking an already-checked "Default" on a recommendation-tracking
        // role produces an identical profile — writing and broadcasting it would be pure churn.
        let current = agentModelsProfile(for: scope)
        let next = current.replacingRoleModelParameter(
            selections,
            for: roleRawValue,
            displayedSelectionID: displayedSelectionID
        )
        guard next != current else { return }
        updateAgentModelsProfile(scope: scope) { profile in
            profile = next
        }
    }

    package func copyAgentModelsProfile(
        from source: AgentModelsEditingScope,
        to destination: AgentModelsEditingScope
    ) {
        let profile = agentModelsProfile(for: source)
        switch destination {
        case .global:
            setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .userInitiated)
        case let .workspace(workspaceID):
            let oldProfile = agentModelsSettingsByWorkspaceID[workspaceID]?.profile
            let normalized = normalizedAgentModelsProfile(profile)
            agentModelsSettingsByWorkspaceID[workspaceID] = WorkspaceAgentModelsSettings(
                inheritanceMode: .useWorkspaceOverrides,
                profile: normalized,
                agentRepromptEnabled: agentModelsSettingsByWorkspaceID[workspaceID]?.agentRepromptEnabled
            )
            recordAgentModelsProfileWriteDiagnostic(
                scope: .workspace,
                workspaceID: workspaceID,
                oldProfile: oldProfile,
                newProfile: normalized,
                attemptedProfile: profile
            )
            save()
            postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
        }
    }

    // MARK: - Scalar Preferences

    package nonisolated func appearanceModeRaw() -> String {
        values.scalars.ui?.appearanceMode ?? Self.defaultAppearanceModeRaw
    }

    package func setAppearanceModeRaw(_ raw: String, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.appearanceMode = raw
        }
    }

    package func useTransparency() -> Bool {
        scalarPreferences.ui?.useTransparency ?? true
    }

    package func setUseTransparency(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.useTransparency = enabled
        }
    }

    package func collapseLatestFileChanges() -> Bool {
        scalarPreferences.ui?.collapseLatestFileChanges ?? false
    }

    package func setCollapseLatestFileChanges(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.collapseLatestFileChanges = enabled
        }
    }

    package nonisolated func showTooltips() -> Bool {
        values.scalars.ui?.showTooltips ?? true
    }

    package func setShowTooltips(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.showTooltips = enabled
        }
    }

    package func showDatesInMessageTimestamps() -> Bool {
        scalarPreferences.ui?.showDatesInMessageTimestamps ?? false
    }

    package func setShowDatesInMessageTimestamps(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.showDatesInMessageTimestamps = enabled
        }
    }

    package var shownOptionalToolbarButtons: Set<OptionalToolbarButton> {
        Self.shownOptionalToolbarButtons(in: scalarPreferences)
    }

    private static func shownOptionalToolbarButtons(in preferences: GlobalScalarPreferences) -> Set<OptionalToolbarButton> {
        Set(OptionalToolbarButton.allCases.filter { button in
            preferences.ui?[keyPath: button.preference] ?? true
        })
    }

    package func setOptionalToolbarButton(_ button: OptionalToolbarButton, shown: Bool) {
        guard shownOptionalToolbarButtons.contains(button) != shown else { return }
        updateUIScalar(commit: true) { $0[keyPath: button.preference] = shown }
    }

    package nonisolated func enableKeyboardShortcuts() -> Bool {
        values.scalars.ui?.enableKeyboardShortcuts ?? true
    }

    package func setEnableKeyboardShortcuts(_ enabled: Bool, commit: Bool = true) {
        updateUIScalar(commit: commit) { settings in
            settings.enableKeyboardShortcuts = enabled
        }
    }

    // MARK: - History

    package func contextBuilderBehaviorSettings() -> ContextBuilderBehaviorSettings {
        let settings = scalarPreferences.contextBuilder
        return ContextBuilderBehaviorSettings(
            contextTokenBudget: settings?.contextTokenBudget ?? ContextBuilderDefaults.contextTokenBudget,
            analysisTokenBudget: ContextBuilderDefaults.normalizedAnalysisTokenBudget(
                settings?.analysisTokenBudget ?? ContextBuilderDefaults.analysisTokenBudget
            ),
            enhancementMode: settings?.enhancementMode.flatMap(PromptEnhancementMode.init(rawValue:))
                ?? ContextBuilderDefaults.enhancementMode,
            questionTimeoutSeconds: settings?.questionTimeoutSeconds ?? ContextBuilderDefaults.questionTimeoutSeconds,
            allowUIClarifyingQuestions: settings?.allowUIClarifyingQuestions
                ?? ContextBuilderDefaults.allowUIClarifyingQuestions,
            allowMCPClarifyingQuestions: settings?.allowMCPClarifyingQuestions
                ?? ContextBuilderDefaults.allowMCPClarifyingQuestions,
            followUpAnalysisEnabled: settings?.followUpAnalysisEnabled
                ?? ContextBuilderDefaults.followUpAnalysisEnabled
        )
    }

    package func setContextBuilderBehaviorSettings(
        _ settings: ContextBuilderBehaviorSettings,
        commit: Bool = true
    ) {
        let persisted = GlobalScalarPreferences.ContextBuilderSettings(
            contextTokenBudget: settings.contextTokenBudget,
            analysisTokenBudget: ContextBuilderDefaults.normalizedAnalysisTokenBudget(settings.analysisTokenBudget),
            enhancementMode: settings.enhancementMode.rawValue,
            questionTimeoutSeconds: settings.questionTimeoutSeconds,
            allowUIClarifyingQuestions: settings.allowUIClarifyingQuestions,
            allowMCPClarifyingQuestions: settings.allowMCPClarifyingQuestions,
            followUpAnalysisEnabled: settings.followUpAnalysisEnabled
        )
        guard scalarPreferences.contextBuilder != persisted else { return }
        updateScalarPreferences(commit: commit) { preferences in
            preferences.contextBuilder = persisted
        }
    }

    package nonisolated func promptSectionsOrderRaw() -> String {
        values.scalars.promptPackaging?.promptSectionsOrder ?? ""
    }

    package func setPromptSectionsOrderRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.promptSectionsOrder = raw
        }
    }

    package nonisolated func duplicateUserInstructionsAtTop() -> Bool {
        values.scalars.promptPackaging?.duplicateUserInstructionsAtTop ?? false
    }

    package func setDuplicateUserInstructionsAtTop(_ enabled: Bool, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.duplicateUserInstructionsAtTop = enabled
        }
    }

    package nonisolated func filePathDisplayOptionRaw() -> String {
        values.scalars.promptPackaging?.filePathDisplayOption ?? Self.defaultFilePathDisplayOptionRaw
    }

    package func setFilePathDisplayOptionRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.filePathDisplayOption = raw
        }
    }

    package nonisolated func selectedFilesSortMethodRaw() -> String {
        values.scalars.promptPackaging?.selectedFilesSortMethod ?? Self.defaultSelectedFilesSortMethodRaw
    }

    package func setSelectedFilesSortMethodRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.selectedFilesSortMethod = raw
        }
    }

    package func fileEditFormatRaw() -> String {
        scalarPreferences.promptPackaging?.fileEditFormat ?? Self.defaultFileEditFormatRaw
    }

    package func setFileEditFormatRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.fileEditFormat = raw
        }
    }

    package nonisolated func includeDatetimeInUserInstructions() -> Bool {
        values.scalars.promptPackaging?.includeDatetimeInUserInstructions ?? false
    }

    package func setIncludeDatetimeInUserInstructions(_ enabled: Bool, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.includeDatetimeInUserInstructions = enabled
        }
    }

    package nonisolated func customPlanningPrompt() -> String {
        values.scalars.promptPackaging?.customPlanningPrompt ?? ""
    }

    package func setCustomPlanningPrompt(_ prompt: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.customPlanningPrompt = prompt
        }
    }

    package nonisolated func modelTemperature() -> Double {
        values.scalars.promptPackaging?.modelTemperature ?? 0.0
    }

    package func setModelTemperature(_ temperature: Double, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.modelTemperature = temperature
        }
    }

    package nonisolated func shouldSetModelTemperature() -> Bool {
        values.scalars.promptPackaging?.setModelTemperature ?? true
    }

    package func setShouldSetModelTemperature(_ enabled: Bool, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.setModelTemperature = enabled
        }
    }

    package func complexEditStrategyRaw() -> String {
        scalarPreferences.promptPackaging?.complexEditStrategy ?? Self.defaultComplexEditStrategyRaw
    }

    package func setComplexEditStrategyRaw(_ raw: String, commit: Bool = true) {
        updatePromptPackagingScalar(commit: commit) { settings in
            settings.complexEditStrategy = raw
        }
    }

    package nonisolated func preferredComposeModelRaw() -> String? {
        values.scalars.modelSelection?.preferredComposeModel
    }

    package func setPreferredComposeModelRaw(
        _ raw: String?,
        commit: Bool = true,
        reason: String? = nil,
        honorSync: Bool = false,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        function: StaticString = #function
    ) {
        let oldAgentModelsProfile = globalAgentModelsProfile()
        let oldPreferred = scalarPreferences.modelSelection?.preferredComposeModel
        let oldPlanning = scalarPreferences.modelSelection?.planningModel
        let wasSynchronized = resolvedSyncChatModelWithOracleFromCurrentPreferences()
        let hasModel = Self.trimmedNonEmptyModelRaw(raw) != nil
        let shouldMirror = honorSync && wasSynchronized && hasModel
        updateModelSelectionScalar(commit: commit) { settings in
            settings.preferredComposeModel = raw
            if shouldMirror {
                settings.planningModel = raw
            }
            if settings.syncChatModelWithOracle == true,
               !Self.isValidSynchronizedModelTuple(
                   planning: settings.planningModel,
                   compose: settings.preferredComposeModel
               )
            {
                settings.syncChatModelWithOracle = false
            }
        }
        recordSettingsWriteDiagnostic(
            key: "preferredComposeModelRaw",
            oldValue: oldPreferred,
            newValue: raw,
            commit: commit,
            reason: reason,
            fileID: fileID,
            line: line,
            function: function
        )
        if shouldMirror, oldPlanning != raw {
            recordSettingsWriteDiagnostic(
                key: "planningModelRaw",
                oldValue: oldPlanning,
                newValue: raw,
                commit: commit,
                reason: syncSiblingReason(from: reason),
                fileID: fileID,
                line: line,
                function: function
            )
        }
        if globalAgentModelsProfile() != oldAgentModelsProfile {
            postAgentModelsSettingsDidChange(scope: .global)
        }
    }

    package nonisolated func planningModelRaw() -> String? {
        values.scalars.modelSelection?.planningModel
    }

    package func setPlanningModelRaw(
        _ raw: String?,
        commit: Bool = true,
        reason: String? = nil,
        honorSync: Bool = false,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        function: StaticString = #function
    ) {
        let oldAgentModelsProfile = globalAgentModelsProfile()
        let oldPlanning = scalarPreferences.modelSelection?.planningModel
        let oldPreferred = scalarPreferences.modelSelection?.preferredComposeModel
        let wasSynchronized = resolvedSyncChatModelWithOracleFromCurrentPreferences()
        let hasModel = Self.trimmedNonEmptyModelRaw(raw) != nil
        let shouldMirror = honorSync && wasSynchronized && hasModel
        updateModelSelectionScalar(commit: commit) { settings in
            settings.planningModel = raw
            if shouldMirror {
                settings.preferredComposeModel = raw
            }
            if settings.syncChatModelWithOracle == true,
               !Self.isValidSynchronizedModelTuple(
                   planning: settings.planningModel,
                   compose: settings.preferredComposeModel
               )
            {
                settings.syncChatModelWithOracle = false
            }
        }
        recordSettingsWriteDiagnostic(
            key: "planningModelRaw",
            oldValue: oldPlanning,
            newValue: raw,
            commit: commit,
            reason: reason,
            fileID: fileID,
            line: line,
            function: function
        )
        if shouldMirror, oldPreferred != raw {
            recordSettingsWriteDiagnostic(
                key: "preferredComposeModelRaw",
                oldValue: oldPreferred,
                newValue: raw,
                commit: commit,
                reason: syncSiblingReason(from: reason),
                fileID: fileID,
                line: line,
                function: function
            )
        }
        if globalAgentModelsProfile() != oldAgentModelsProfile {
            postAgentModelsSettingsDidChange(scope: .global)
        }
    }

    package nonisolated func additionalOracleModelRaws() -> [String] {
        values.scalars.modelSelection?.additionalOracleModels ?? []
    }

    package func setAdditionalOracleModelRaws(_ raws: [String], commit: Bool = true) throws {
        let normalized = try OracleRosterContract.normalizedAdditionalModelIDs(raws)
        guard normalized != additionalOracleModelRaws() else { return }
        updateModelSelectionScalar(commit: commit) { settings in
            settings.additionalOracleModels = normalized.isEmpty ? nil : normalized
        }
        postAgentModelsSettingsDidChange(scope: .global)
    }

    package nonisolated func syncChatModelWithOracle() -> Bool {
        resolvedSyncChatModelWithOracleFromCurrentPreferences()
    }

    package func setSyncChatModelWithOracle(
        _ enabled: Bool,
        commit: Bool = true,
        reason: String? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        function: StaticString = #function
    ) {
        let oldAgentModelsProfile = globalAgentModelsProfile()
        let oldStoredValue = scalarPreferences.modelSelection?.syncChatModelWithOracle.map(String.init)
        let oldPreferred = scalarPreferences.modelSelection?.preferredComposeModel
        let planning = scalarPreferences.modelSelection?.planningModel
        let canEnable = enabled && Self.trimmedNonEmptyModelRaw(planning) != nil
        let shouldSnap = canEnable && planning != oldPreferred
        updateModelSelectionScalar(commit: commit) { settings in
            settings.syncChatModelWithOracle = canEnable
            if shouldSnap {
                settings.preferredComposeModel = planning
            }
        }
        recordSettingsWriteDiagnostic(
            key: "syncChatModelWithOracle",
            oldValue: oldStoredValue,
            newValue: String(canEnable),
            commit: commit,
            reason: reason,
            fileID: fileID,
            line: line,
            function: function
        )
        if shouldSnap {
            recordSettingsWriteDiagnostic(
                key: "preferredComposeModelRaw",
                oldValue: oldPreferred,
                newValue: planning,
                commit: commit,
                reason: syncSnapReason(from: reason),
                fileID: fileID,
                line: line,
                function: function
            )
        }
        if globalAgentModelsProfile() != oldAgentModelsProfile {
            postAgentModelsSettingsDidChange(scope: .global)
        }
    }

    package func mcpStrictConnectionApproval() -> Bool {
        scalarPreferences.mcp?.strictConnectionApproval ?? false
    }

    package func setMCPStrictConnectionApproval(_ enabled: Bool, commit: Bool = true) {
        updateMCPScalar(commit: commit) { settings in
            settings.strictConnectionApproval = enabled
        }
    }

    package func mcpAutoStart() -> Bool {
        scalarPreferences.mcp?.autoStart ?? true
    }

    package func setMCPAutoStart(_ enabled: Bool, commit: Bool = true) {
        updateMCPScalar(commit: commit) { settings in
            settings.autoStart = enabled
        }
    }

    package nonisolated func mcpShowModelPresets() -> Bool {
        values.scalars.mcp?.showModelPresets ?? false
    }

    package func setMCPShowModelPresets(_ enabled: Bool, commit: Bool = true) {
        updateMCPScalar(commit: commit) { settings in
            settings.showModelPresets = enabled
        }
    }

    package func mcpTemporarilyDisablePresets() -> Bool {
        scalarPreferences.mcp?.temporarilyDisablePresets ?? false
    }

    package func setMCPTemporarilyDisablePresets(_ enabled: Bool, commit: Bool = true) {
        updateMCPScalar(commit: commit) { settings in
            settings.temporarilyDisablePresets = enabled
        }
    }

    package nonisolated func respectGitignore() -> Bool {
        values.scalars.fileSystem?.respectGitignore ?? true
    }

    package func setRespectGitignore(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.respectGitignore = enabled
        }
    }

    package nonisolated func respectRepoIgnore() -> Bool {
        values.scalars.fileSystem?.respectRepoIgnore ?? true
    }

    package func setRespectRepoIgnore(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.respectRepoIgnore = enabled
        }
    }

    package nonisolated func respectCursorignore() -> Bool {
        values.scalars.fileSystem?.respectCursorignore ?? true
    }

    package func setRespectCursorignore(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.respectCursorignore = enabled
        }
    }

    package nonisolated func globalIgnoreDefaults() -> String {
        if let stored = values.scalars.fileSystem?.globalIgnoreDefaults {
            return stored
        }
        return IgnoreSettingsDefaults.canonicalGlobalIgnoreDefaults
    }

    package func setGlobalIgnoreDefaults(_ content: String, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.globalIgnoreDefaults = content
        }
    }

    package nonisolated func enableHierarchicalIgnores() -> Bool {
        values.scalars.fileSystem?.enableHierarchicalIgnores ?? true
    }

    package func setEnableHierarchicalIgnores(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.enableHierarchicalIgnores = enabled
        }
    }

    package nonisolated func skipSymlinks() -> Bool {
        values.scalars.fileSystem?.skipSymlinks ?? true
    }

    package func setSkipSymlinks(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.skipSymlinks = enabled
        }
    }

    package nonisolated func showEmptyFolders() -> Bool {
        values.scalars.fileSystem?.showEmptyFolders ?? false
    }

    package nonisolated func fileSystemSettingsSnapshot() -> FileSystemSettingsSnapshot {
        let settings = values.scalars.fileSystem
        return FileSystemSettingsSnapshot(
            respectRepoIgnore: settings?.respectRepoIgnore ?? true,
            respectCursorignore: settings?.respectCursorignore ?? true,
            globalIgnoreDefaults: settings?.globalIgnoreDefaults ?? IgnoreSettingsDefaults.canonicalGlobalIgnoreDefaults,
            enableHierarchicalIgnores: settings?.enableHierarchicalIgnores ?? true,
            skipSymlinks: settings?.skipSymlinks ?? true,
            showEmptyFolders: settings?.showEmptyFolders ?? false
        )
    }

    package func setShowEmptyFolders(_ enabled: Bool, commit: Bool = true) {
        updateFileSystemScalar(commit: commit) { settings in
            settings.showEmptyFolders = enabled
        }
    }

    package nonisolated func showBuiltInWorkflowCleanupGuidance() -> Bool {
        values.scalars.agentMode?.showBuiltInWorkflowCleanupGuidance ?? true
    }

    package func setShowBuiltInWorkflowCleanupGuidance(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.showBuiltInWorkflowCleanupGuidance = enabled
        }
    }

    package func setCodexMemoriesEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexMemoriesEnabled = enabled
        }
    }

    package func setCodexAppsEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexAppsEnabled = enabled
        }
    }

    package func setCodexPluginsEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexPluginsEnabled = enabled
        }
    }

    package func setCodexMCPElicitationEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexMCPElicitationEnabled = enabled
        }
    }

    package func setCodexToolSuggestionsEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexToolSuggestionsEnabled = enabled
        }
    }

    package func globalCodexHookApprovalStrictModeEnabled() -> Bool {
        scalarPreferences.agentMode?.codexHookApprovalStrictModeEnabled ?? false
    }

    package func codexHookApprovalStrictModeWorkspaceOverride(workspaceID: UUID) -> Bool? {
        scalarPreferences.agentMode?.codexHookApprovalStrictModeWorkspaceOverrides?[workspaceID.uuidString]
    }

    package nonisolated func codexHookApprovalStrictModeEnabled(workspaceID: UUID?) -> Bool {
        sessionSettings().codexHookApprovalStrictModeEnabled(workspaceID: workspaceID)
    }

    package func setGlobalCodexHookApprovalStrictModeEnabled(_ enabled: Bool, commit: Bool = true) {
        updateAgentModeScalar(commit: commit) { settings in
            settings.codexHookApprovalStrictModeEnabled = enabled
        }
    }

    package func setCodexHookApprovalStrictModeEnabled(
        _ enabled: Bool,
        workspaceID: UUID?,
        commit: Bool = true
    ) {
        if let workspaceID,
           codexHookApprovalStrictModeWorkspaceOverride(workspaceID: workspaceID) != nil
        {
            setCodexHookApprovalStrictModeOverride(enabled, for: workspaceID, commit: commit)
        } else {
            setGlobalCodexHookApprovalStrictModeEnabled(enabled, commit: commit)
        }
    }

    package func setCodexHookApprovalStrictModeOverride(
        _ override: Bool?,
        for workspaceID: UUID,
        commit: Bool = true
    ) {
        updateAgentModeScalar(commit: commit) { settings in
            var overrides = settings.codexHookApprovalStrictModeWorkspaceOverrides ?? [:]
            overrides[workspaceID.uuidString] = override
            settings.codexHookApprovalStrictModeWorkspaceOverrides = overrides.isEmpty ? nil : overrides
        }
    }

    package func providerEnvironmentWithheldNames() -> [String] {
        scalarPreferences.agentMode?.providerEnvironmentWithheldNames ?? []
    }

    package func providerEnvironmentPassthroughNames(for provider: String) -> [String] {
        scalarPreferences.agentMode?.providerEnvironmentPassthroughNames?[provider] ?? []
    }

    @discardableResult
    package func setProviderEnvironmentWithheldNames(_ names: [String], commit: Bool = true) -> Bool {
        guard let normalized = ProviderEnvironmentNames.normalized(names) else { return false }
        updateAgentModeScalar(commit: commit) {
            $0.providerEnvironmentWithheldNames = normalized.isEmpty ? nil : normalized
        }
        return true
    }

    @discardableResult
    package func setProviderEnvironmentPassthroughNames(_ names: [String], for provider: String, commit: Bool = true) -> Bool {
        guard !provider.isEmpty, let normalized = ProviderEnvironmentNames.normalized(names) else { return false }
        updateAgentModeScalar(commit: commit) {
            var providers = $0.providerEnvironmentPassthroughNames ?? [:]
            providers[provider] = normalized.isEmpty ? nil : normalized
            $0.providerEnvironmentPassthroughNames = providers.isEmpty ? nil : providers
        }
        return true
    }

    /// One in-memory mutation and one raw-preserving write for the UI's paired controls.
    @discardableResult
    package func setProviderEnvironmentFiltering(withheldNames: [String], passthroughNames: [String], for provider: String) -> Bool {
        guard !provider.isEmpty,
              let withheld = ProviderEnvironmentNames.normalized(withheldNames),
              let passthrough = ProviderEnvironmentNames.normalized(passthroughNames)
        else { return false }
        updateAgentModeScalar(commit: false) {
            $0.providerEnvironmentWithheldNames = withheld.isEmpty ? nil : withheld
            var providers = $0.providerEnvironmentPassthroughNames ?? [:]
            providers[provider] = passthrough.isEmpty ? nil : passthrough
            $0.providerEnvironmentPassthroughNames = providers.isEmpty ? nil : providers
        }
        return save()
    }

    package func providerEnvironmentRemovedNames(for provider: String) -> Set<String> {
        Set(providerEnvironmentWithheldNames()).subtracting(providerEnvironmentPassthroughNames(for: provider))
    }

    package nonisolated func subagentDefaultWaitSeconds() -> Int {
        MCPTimeoutPolicy.resolvedSubagentDefaultWaitSeconds(
            values.scalars.agentMode?.subagentDefaultWaitSeconds
        )
    }

    @discardableResult
    package func setSubagentDefaultWaitSeconds(_ seconds: Int, commit: Bool = true) -> Bool {
        guard MCPTimeoutPolicy.isSupportedSubagentDefaultWaitSeconds(seconds) else {
            return false
        }

        let proposedValue = seconds == Int(MCPTimeoutPolicy.agentLifecycleDefaultWaitSeconds) ? nil : seconds
        guard scalarPreferences.agentMode?.subagentDefaultWaitSeconds != proposedValue else {
            return true
        }

        updateAgentModeScalar(commit: commit) { settings in
            settings.subagentDefaultWaitSeconds = proposedValue
        }
        return true
    }

    package func allowsSelfWakeConfiguration(for identity: MCPFilesystemIdentity = .current) -> Bool {
        scalarPreferences.agentMode?.allowsSelfWakeConfiguration ?? identity.allowsSelfWakeConfigurationByDefault
    }

    /// Compares with the stored value, so a choice that matches the product default is still saved.
    package func setAllowsSelfWakeConfiguration(_ allowed: Bool) {
        guard scalarPreferences.agentMode?.allowsSelfWakeConfiguration != allowed else { return }
        updateAgentModeScalar(commit: true) { $0.allowsSelfWakeConfiguration = allowed }
    }

    package func automaticWakesPaused() -> Bool {
        scalarPreferences.agentMode?.automaticWakesPaused ?? false
    }

    package func setAutomaticWakesPaused(_ paused: Bool, commit: Bool = true) {
        guard automaticWakesPaused() != paused else { return }
        updateAgentModeScalar(commit: commit) { $0.automaticWakesPaused = paused }
    }

    /// Zero or nil means unlimited (off). Negative persisted values fall back to zero.
    package static func normalizedAutomaticLinkTurnLimit(_ raw: Int?) -> Int {
        guard let raw, raw > 0 else { return 0 }
        return raw
    }

    /// Strict integer parsing for user edits: accepts 0 or any positive Int representable by SQLite Int64.
    /// Rejects empty, fractional, negative, non-ASCII, or overflowing input without mutating state.
    package static func parseAutomaticLinkTurnLimitInput(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(trimmed),
              value >= 0,
              Int64(exactly: value) != nil
        else {
            return nil
        }
        return value
    }

    package func automaticLinkTurnLimit() -> Int {
        Self.normalizedAutomaticLinkTurnLimit(scalarPreferences.agentMode?.automaticLinkTurnLimit)
    }

    @discardableResult
    package func setAutomaticLinkTurnLimit(_ limit: Int, commit: Bool = true) -> Bool {
        guard limit >= 0, Int64(exactly: limit) != nil else { return false }
        guard automaticLinkTurnLimit() != limit else { return true }
        updateAgentModeScalar(commit: commit) { $0.automaticLinkTurnLimit = limit }
        return true
    }

    /// Zero disables proactive compaction. Invalid persisted values fall back to the default.
    package func claudeWakeCompactionThresholdPercent() -> Int {
        let percent = scalarPreferences.agentMode?.claudeWakeCompactionThresholdPercent ?? 80
        return percent == 0 || (70 ... 90).contains(percent) ? percent : 80
    }

    package func setClaudeWakeCompactionThresholdPercent(_ percent: Int) {
        guard percent == 0 || (70 ... 90).contains(percent) else { return }
        updateAgentModeScalar(commit: true) { $0.claudeWakeCompactionThresholdPercent = percent }
    }

    package func agentSessionHandoffInstructions() -> String {
        scalarPreferences.agentMode?.agentSessionHandoffInstructions ?? ""
    }

    #if DEBUG
        package nonisolated func claudeRawEventLoggingEnabled() -> Bool {
            defaults.bool(forKey: "claudeRawEventLoggingEnabled")
        }

        package func setClaudeRawEventLoggingEnabled(_ enabled: Bool) {
            defaults.set(enabled, forKey: "claudeRawEventLoggingEnabled")
        }

        package nonisolated func claudeRawEventLogFilePath() -> String {
            defaults.string(forKey: "claudeRawEventLogFilePath") ?? ""
        }

        package func setClaudeRawEventLogFilePath(_ path: String) {
            if path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                defaults.removeObject(forKey: "claudeRawEventLogFilePath")
            } else {
                defaults.set(path, forKey: "claudeRawEventLogFilePath")
            }
        }

        package nonisolated func agentModePerfDiagnosticsEnabled() -> Bool {
            defaults.bool(forKey: "enableAgentModePerfDiagnostics")
        }

        package func setAgentModePerfDiagnosticsEnabled(_ enabled: Bool) {
            defaults.set(enabled, forKey: "enableAgentModePerfDiagnostics")
        }

        package nonisolated func agentModePerfDiagnosticsOSLogEnabled() -> Bool {
            defaults.bool(forKey: "emitAgentModePerfDiagnosticsToOSLog")
        }

        package func setAgentModePerfDiagnosticsOSLogEnabled(_ enabled: Bool) {
            defaults.set(enabled, forKey: "emitAgentModePerfDiagnosticsToOSLog")
        }

    #endif

    package nonisolated func restrictMCPAgentDiscoveryToRoleLabels() -> Bool {
        values.scalars.agentMode?.restrictMCPAgentDiscoveryToRoleLabels ?? false
    }

    package func setRestrictMCPAgentDiscoveryToRoleLabels(_ enabled: Bool, commit: Bool = true) {
        let oldValue = restrictMCPAgentDiscoveryToRoleLabels()
        updateAgentModeScalar(commit: commit) { settings in
            settings.restrictMCPAgentDiscoveryToRoleLabels = enabled
        }
        if oldValue != enabled {
            postAgentModelsSettingsDidChange(scope: .global)
        }
    }

    package func modelDiffOverrides() -> [String: Bool] {
        scalarPreferences.modelOverrides?.diffOverrides ?? [:]
    }

    package func setModelDiffOverrides(_ overrides: [String: Bool], commit: Bool = true) {
        updateModelOverridesScalar(commit: commit) { settings in
            settings.diffOverrides = overrides
        }
    }

    package func modelStreamOverrides() -> [String: Bool] {
        scalarPreferences.modelOverrides?.streamOverrides ?? [:]
    }

    package func setModelStreamOverrides(_ overrides: [String: Bool], commit: Bool = true) {
        updateModelOverridesScalar(commit: commit) { settings in
            settings.streamOverrides = overrides
        }
    }

    package func modelTemperatureOverrides() -> [String: Double] {
        scalarPreferences.modelOverrides?.temperatureOverrides ?? [:]
    }

    package func setModelTemperatureOverrides(_ overrides: [String: Double], commit: Bool = true) {
        updateModelOverridesScalar(commit: commit) { settings in
            settings.temperatureOverrides = overrides
        }
    }

    package func modelResponsesOverrides() -> [String: Bool] {
        scalarPreferences.modelOverrides?.responsesOverrides ?? [:]
    }

    package func setModelResponsesOverrides(_ overrides: [String: Bool], commit: Bool = true) {
        updateModelOverridesScalar(commit: commit) { settings in
            settings.responsesOverrides = overrides
        }
    }

    package func updateModelOverrides(
        _ mutation: (inout GlobalScalarPreferences.ModelOverrideSettingsData) -> Void,
        commit: Bool = true
    ) {
        updateModelOverridesScalar(commit: commit, mutation)
    }

    // MARK: - Notifications

    package func updateNotificationSettings(
        commit: Bool = true,
        _ mutation: (inout GlobalScalarPreferences.NotificationSettings) -> Void
    ) {
        let before = scalarPreferences.notifications
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.notifications ?? GlobalScalarPreferences.NotificationSettings()
            mutation(&settings)
            preferences.notifications = settings
        }
        if before != scalarPreferences.notifications {
            emit(.notificationPreferencesChanged)
        }
    }

    // MARK: - Optional Features & Any-Thread Session Settings

    package nonisolated func optionalFeatures() -> OptionalFeatureSnapshot {
        optionalFeaturesLock.withLock { $0 }
    }

    /// The shared store's answer for synchronous code off the main actor, which cannot reach `shared`.
    package nonisolated static func sharedOptionalFeatures() -> OptionalFeatureSnapshot {
        sharedOptionalFeaturesLock.withLock { $0 }
    }

    /// Any-thread snapshot of all global settings consumed by agent sessions, providers, and links.
    package nonisolated func sessionSettings() -> AgentSessionSettingsSnapshot {
        sessionSettingsLock.withLock { $0 }
    }

    /// The shared store's session settings for synchronous code off the main actor, which cannot reach `shared`.
    package nonisolated static func sharedSessionSettings() -> AgentSessionSettingsSnapshot {
        sharedSessionSettingsLock.withLock { $0 }
    }

    /// Any-thread Codex hook strict-mode read backed by this store's lock-protected snapshot.
    package nonisolated func codexHookApprovalStrictModeEnabledSnapshot(workspaceID: UUID?) -> Bool {
        sessionSettings().codexHookApprovalStrictModeEnabled(workspaceID: workspaceID)
    }

    private nonisolated static let sharedOptionalFeaturesLock = OSAllocatedUnfairLock(initialState: OptionalFeatureSnapshot())
    private nonisolated static let sharedSessionSettingsLock = OSAllocatedUnfairLock(initialState: AgentSessionSettingsSnapshot())

    /// The user's saved choice, or `nil` if they have not made one.
    package func storedFeatureChoice(_ feature: OptionalFeature) -> Bool? {
        guard let key = Self.legacyFeatureDefaultsKey(feature) else {
            let features = scalarPreferences.features
            if OptionalFeature.compatibleConnectors.contains(feature), let legacy = features?["compatibleBackends"] {
                // Keep inherited values out of the typed migration baseline until the first split write.
                if !legacy, scalarPreferences.compatibleSplitSavedAt == nil { return false }
                return features?[feature.rawValue] ?? legacy
            }
            return features?[feature.rawValue]
        }
        return defaults.object(forKey: key) == nil ? nil : defaults.bool(forKey: key)
    }

    /// Saves several choices as one write and at most one published change.
    @discardableResult
    package func setFeatures(_ choices: [OptionalFeature: Bool]) -> Bool {
        var features = scalarPreferences.features ?? [:]
        for (feature, isOn) in choices {
            if let key = Self.legacyFeatureDefaultsKey(feature) {
                defaults.set(isOn, forKey: key)
            } else {
                features[feature.rawValue] = isOn
            }
        }
        let children = OptionalFeature.compatibleConnectors
        let split = children.contains { choices[$0] != nil }
        if split {
            for child in children where choices[child] == nil {
                features[child.rawValue] = optionalFeatures().isOn(child)
            }
            features["compatibleBackends"] = children.allSatisfy { features[$0.rawValue] == true }
        }
        let changesAnswer = split && children.contains { features[$0.rawValue] != optionalFeatures().isOn($0) }
        if features != scalarPreferences.features ?? [:] || changesAnswer {
            if choices.keys.contains(where: \.isAgentConnector) {
                var preferences = scalarPreferences
                preferences.features = features
                if split {
                    let on = children.filter { features[$0.rawValue] == true }
                    preferences.compatibleSplitSavedAt = on.isEmpty || on.count == children.count ? nil : Date()
                }
                var document = makeDocument()
                document.scalarPreferences = preferences
                guard persist({ try $0.save(document) }) else {
                    refreshOptionalFeatures()
                    return false
                }
                objectWillChange.send()
                scalarPreferences = preferences
            } else {
                updateScalarPreferences(commit: true) { $0.features = features }
            }
        }
        refreshOptionalFeatures()
        return true
    }

    private static func resolvedPreferences(_ document: GlobalSettingsDocument) -> GlobalScalarPreferences {
        var preferences = document.scalarPreferences ?? GlobalScalarPreferences()
        if preferences.compatibleSplitSavedAt != document.updatedAt { preferences.compatibleSplitSavedAt = nil }
        return preferences
    }

    /// These two switches predate the `features` group. They stay in user defaults so that an older
    /// build never reopens the remote gateway from a stale value.
    static func legacyFeatureDefaultsKey(_ feature: OptionalFeature) -> String? {
        switch feature {
        case .mobileRemote: MCPFilesystemIdentity.current.authorityPreferenceKey("RepoPrompt.remote.gatewayEnabled")
        case .operatorPresence: "agentModeOperatorPresenceEnabled"
        default: nil
        }
    }

    private func refreshOptionalFeatures() {
        let stored = OptionalFeature.allCases.reduce(into: [OptionalFeature: Bool]()) {
            $0[$1] = storedFeatureChoice($1)
        }
        let current = optionalFeatures()
        let updated = current.updated(stored: stored)
        guard updated != current else { return }
        objectWillChange.send()
        optionalFeaturesLock.withLock { $0 = updated }
        refreshSessionSettings()
        optionalFeaturesSubject.send(updated)
    }

    private func refreshSessionSettings() {
        let next = makeSessionSettingsSnapshot()
        sessionSettingsLock.withLock { current in
            if current != next {
                current = next
            }
        }
    }

    private func makeSessionSettingsSnapshot() -> AgentSessionSettingsSnapshot {
        let agentMode = scalarPreferences.agentMode
        let globalProfile = globalAgentModelsProfile()
        let globalPins = globalProfile.mcpAgentRoleModelParameters?.mapValues {
            $0.map(AgentSessionSettingsSnapshot.ModelParameterPinSnapshot.init)
        }
        var workspaceOverrides: [UUID: AgentSessionSettingsSnapshot.WorkspaceAgentModelsSnapshot] = [:]
        for (workspaceID, settings) in agentModelsSettingsByWorkspaceID
            where settings.inheritanceMode == .useWorkspaceOverrides
        {
            guard let profile = settings.profile else { continue }
            workspaceOverrides[workspaceID] = AgentSessionSettingsSnapshot.WorkspaceAgentModelsSnapshot(
                restrictMCPAgentDiscoveryToRoleLabels: profile.restrictMCPAgentDiscoveryToRoleLabels,
                mcpAgentRoleOverrides: profile.mcpAgentRoleOverrides,
                mcpAgentRoleModelParameters: profile.mcpAgentRoleModelParameters?.mapValues {
                    $0.map(AgentSessionSettingsSnapshot.ModelParameterPinSnapshot.init)
                }
            )
        }
        var worktreeIdentities: [String: [String: AgentSessionSettingsSnapshot.WorktreeVisualIdentitySnapshot]] = [:]
        if let repositories = globalDefaults.worktreeVisualIdentitiesByRepositoryID {
            for (repositoryID, bucket) in repositories {
                worktreeIdentities[repositoryID] = bucket.identitiesByWorktreeID.mapValues(
                    AgentSessionSettingsSnapshot.WorktreeVisualIdentitySnapshot.init
                )
            }
        }
        return AgentSessionSettingsSnapshot(
            codexGoalSupportEnabledStored: agentMode?.codexGoalSupportEnabled,
            codexComputerUseEnabledStored: agentMode?.codexComputerUseEnabled,
            codexReasoningSummariesEnabledStored: agentMode?.codexReasoningSummariesEnabled,
            codexMemoriesEnabledStored: agentMode?.codexMemoriesEnabled,
            codexAppsEnabledStored: agentMode?.codexAppsEnabled,
            codexPluginsEnabledStored: agentMode?.codexPluginsEnabled,
            codexMCPElicitationEnabledStored: agentMode?.codexMCPElicitationEnabled,
            codexToolSuggestionsEnabledStored: agentMode?.codexToolSuggestionsEnabled,
            showBuiltInWorkflowCleanupGuidance: showBuiltInWorkflowCleanupGuidance(),
            codexHookApprovalStrictModeEnabled: globalCodexHookApprovalStrictModeEnabled(),
            codexHookApprovalStrictModeWorkspaceOverrides: agentMode?.codexHookApprovalStrictModeWorkspaceOverrides ?? [:],
            claudeWakeCompactionThresholdPercent: claudeWakeCompactionThresholdPercent(),
            automaticWakesPaused: automaticWakesPaused(),
            automaticLinkTurnLimit: automaticLinkTurnLimit(),
            allowsSelfWakeConfigurationStored: agentMode?.allowsSelfWakeConfiguration,
            providerEnvironmentWithheldNames: providerEnvironmentWithheldNames(),
            providerEnvironmentPassthroughNames: agentMode?.providerEnvironmentPassthroughNames ?? [:],
            subagentDefaultWaitSeconds: subagentDefaultWaitSeconds(),
            agentSessionHandoffInstructions: agentSessionHandoffInstructions(),
            providerConversationCleanupActionRaw: agentMode?.providerConversationCleanupAction,
            suppressOversightLinkConfirmation: agentMode?.suppressOversightLinkConfirmation == true,
            restrictMCPAgentDiscoveryToRoleLabels: globalProfile.restrictMCPAgentDiscoveryToRoleLabels,
            globalMCPAgentRoleOverrides: globalProfile.mcpAgentRoleOverrides,
            globalMCPAgentRoleModelParameters: globalPins,
            workspaceAgentModelsOverrides: workspaceOverrides,
            contextBuilderQuestionTimeoutSeconds: scalarPreferences.contextBuilder?.questionTimeoutSeconds
                ?? ContextBuilderDefaults.questionTimeoutSeconds,
            worktreeVisualIdentitiesByRepositoryID: worktreeIdentities,
            optionalFeatures: optionalFeatures()
        )
    }

    package func updateUIScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.UISettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.ui ?? GlobalScalarPreferences.UISettings()
            mutation(&settings)
            preferences.ui = settings
        }
    }

    private func updatePromptPackagingScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.PromptPackagingSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.promptPackaging ?? GlobalScalarPreferences.PromptPackagingSettings()
            mutation(&settings)
            preferences.promptPackaging = settings
        }
    }

    private func updateModelSelectionScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.ModelSelectionSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.modelSelection ?? GlobalScalarPreferences.ModelSelectionSettings()
            mutation(&settings)
            preferences.modelSelection = settings
        }
    }

    private func updateMCPScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.MCPSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.mcp ?? GlobalScalarPreferences.MCPSettings()
            mutation(&settings)
            preferences.mcp = settings
        }
    }

    private func updateFileSystemScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.FileSystemSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.fileSystem ?? GlobalScalarPreferences.FileSystemSettings()
            mutation(&settings)
            preferences.fileSystem = settings
        }
    }

    package func updateAgentModeScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.AgentModeSettings) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.agentMode ?? GlobalScalarPreferences.AgentModeSettings()
            mutation(&settings)
            preferences.agentMode = settings
        }
    }

    private func updateModelOverridesScalar(
        commit: Bool,
        _ mutation: (inout GlobalScalarPreferences.ModelOverrideSettingsData) -> Void
    ) {
        updateScalarPreferences(commit: commit) { preferences in
            var settings = preferences.modelOverrides ?? GlobalScalarPreferences.ModelOverrideSettingsData()
            mutation(&settings)
            preferences.modelOverrides = settings
        }
    }

    package func updateScalarPreferences(commit: Bool, _ mutation: (inout GlobalScalarPreferences) -> Void) {
        let before = scalarPreferences
        mutation(&scalarPreferences)
        // Notify SwiftUI observers (e.g. settings views that bind directly to the
        // typed scalar accessors) whenever a scalar preference changes. The
        // @Published copy/chat collections already
        // cover other edit paths; scalar preferences are private so we fire
        // objectWillChange manually to keep views in sync during the migration
        // window.
        if before != scalarPreferences {
            objectWillChange.send()
        }
        if commit {
            save()
        }
    }

    package enum SubscriptionCatalogPersistenceError: Error {
        case settingsUnavailable
        case writeFailed
    }

    package func subscriptionProfileCatalog() throws -> SubscriptionProfileCatalog {
        guard persistenceBlockReason == nil, !isPendingPreservingMigrationRetry else {
            throw SubscriptionCatalogPersistenceError.settingsUnavailable
        }
        return scalarPreferences.subscriptionProfileCatalog ?? SubscriptionProfileCatalog()
    }

    /// Commit via the canonical generation-checked settings writer before publishing the new catalog.
    /// This changes metadata only; it conveys no provider authorization.
    @discardableResult
    package func updateSubscriptionProfileCatalog<Result>(
        _ mutation: (inout SubscriptionProfileCatalog) throws -> Result
    ) throws -> Result {
        let before = try subscriptionProfileCatalog()
        var catalog = before
        let result = try mutation(&catalog)
        guard catalog != before else { return result }

        var preferences = scalarPreferences
        preferences.subscriptionProfileCatalog = catalog
        var document = makeDocument()
        document.scalarPreferences = preferences
        guard persist({ try $0.save(document) }) else {
            throw SubscriptionCatalogPersistenceError.writeFailed
        }
        objectWillChange.send()
        scalarPreferences = preferences
        return result
    }

    // MARK: - Worktree Visual Identity

    package enum WorktreeVisualIdentityError: Error, Equatable {
        case invalidColorHex(String)
        case emptyRepositoryID
        case emptyWorktreeID
    }

    package func worktreeVisualIdentitiesByRepositoryID() -> [String: WorktreeVisualIdentityRepositoryBucket] {
        globalDefaults.worktreeVisualIdentitiesByRepositoryID ?? [:]
    }

    package func worktreeVisualIdentity(repositoryID: String, worktreeID: String) -> WorktreeVisualIdentity? {
        let repositoryID = normalizedWorktreeIdentityKey(repositoryID)
        let worktreeID = normalizedWorktreeIdentityKey(worktreeID)
        guard !repositoryID.isEmpty, !worktreeID.isEmpty else { return nil }
        return globalDefaults.worktreeVisualIdentitiesByRepositoryID?[repositoryID]?.identitiesByWorktreeID[worktreeID]
    }

    package func fallbackWorktreeVisualIdentity(
        repositoryID: String,
        worktreeID: String,
        label: String? = nil,
        iconName: String? = nil,
        markerStyle: WorktreeVisualMarkerStyle? = nil
    ) -> WorktreeVisualIdentity {
        WorktreeVisualIdentity(
            label: normalizedWorktreeVisualLabel(label),
            colorHex: Self.deterministicWorktreeColorHex(repositoryID: repositoryID, worktreeID: worktreeID),
            iconName: normalizedWorktreeIconName(iconName) ?? WorktreeVisualIdentity.defaultIconName,
            markerStyle: markerStyle ?? WorktreeVisualIdentity.defaultMarkerStyle,
            updatedAt: nil
        )
    }

    package func resolvedWorktreeVisualIdentity(
        repositoryID: String,
        worktreeID: String,
        fallbackLabel: String? = nil,
        fallbackIconName: String? = nil,
        fallbackMarkerStyle: WorktreeVisualMarkerStyle? = nil
    ) -> WorktreeVisualIdentity {
        worktreeVisualIdentity(repositoryID: repositoryID, worktreeID: worktreeID)
            ?? fallbackWorktreeVisualIdentity(
                repositoryID: repositoryID,
                worktreeID: worktreeID,
                label: fallbackLabel,
                iconName: fallbackIconName,
                markerStyle: fallbackMarkerStyle
            )
    }

    @discardableResult
    package func ensureWorktreeVisualIdentity(
        repositoryID: String,
        worktreeID: String,
        label: String? = nil,
        colorHex: String? = nil,
        iconName: String? = nil,
        markerStyle: WorktreeVisualMarkerStyle? = nil,
        updatedAt: Date = Date(),
        commit: Bool = true
    ) throws -> WorktreeVisualIdentity {
        let repositoryID = normalizedWorktreeIdentityKey(repositoryID)
        let worktreeID = normalizedWorktreeIdentityKey(worktreeID)
        guard !repositoryID.isEmpty else { throw WorktreeVisualIdentityError.emptyRepositoryID }
        guard !worktreeID.isEmpty else { throw WorktreeVisualIdentityError.emptyWorktreeID }

        let existing = worktreeVisualIdentity(repositoryID: repositoryID, worktreeID: worktreeID)
        let requestedLabel = normalizedWorktreeVisualLabel(label)
        let requestedColor = try normalizedWorktreeColorHex(colorHex)
        let requestedIconName = normalizedWorktreeIconName(iconName)
        if let existing, requestedLabel == nil, requestedColor == nil, requestedIconName == nil, markerStyle == nil {
            return existing
        }
        let normalizedLabel = requestedLabel ?? existing?.label
        let normalizedColor = requestedColor
            ?? existing?.colorHex
            ?? Self.deterministicWorktreeColorHex(repositoryID: repositoryID, worktreeID: worktreeID)
        let identity = WorktreeVisualIdentity(
            label: normalizedLabel,
            colorHex: normalizedColor,
            iconName: requestedIconName ?? existing?.iconName ?? WorktreeVisualIdentity.defaultIconName,
            markerStyle: markerStyle ?? existing?.markerStyle ?? WorktreeVisualIdentity.defaultMarkerStyle,
            updatedAt: updatedAt
        )
        guard existing != identity else { return identity }
        setValidatedWorktreeVisualIdentity(identity, repositoryID: repositoryID, worktreeID: worktreeID, commit: commit)
        return identity
    }

    package func setWorktreeVisualIdentity(
        _ identity: WorktreeVisualIdentity,
        repositoryID: String,
        worktreeID: String,
        commit: Bool = true
    ) throws {
        let repositoryID = normalizedWorktreeIdentityKey(repositoryID)
        let worktreeID = normalizedWorktreeIdentityKey(worktreeID)
        guard !repositoryID.isEmpty else { throw WorktreeVisualIdentityError.emptyRepositoryID }
        guard !worktreeID.isEmpty else { throw WorktreeVisualIdentityError.emptyWorktreeID }
        let normalizedColor = try normalizedWorktreeColorHex(identity.colorHex) ?? identity.colorHex
        let normalizedIdentity = WorktreeVisualIdentity(
            label: normalizedWorktreeVisualLabel(identity.label),
            colorHex: normalizedColor,
            iconName: normalizedWorktreeIconName(identity.iconName) ?? WorktreeVisualIdentity.defaultIconName,
            markerStyle: identity.markerStyle,
            updatedAt: identity.updatedAt
        )
        setValidatedWorktreeVisualIdentity(
            normalizedIdentity,
            repositoryID: repositoryID,
            worktreeID: worktreeID,
            commit: commit
        )
    }

    private func setValidatedWorktreeVisualIdentity(
        _ identity: WorktreeVisualIdentity,
        repositoryID: String,
        worktreeID: String,
        commit: Bool
    ) {
        var repositories = globalDefaults.worktreeVisualIdentitiesByRepositoryID ?? [:]
        var bucket = repositories[repositoryID] ?? WorktreeVisualIdentityRepositoryBucket()
        let previousLabel = normalizedWorktreeVisualLabel(bucket.identitiesByWorktreeID[worktreeID]?.label)
        bucket.identitiesByWorktreeID[worktreeID] = identity
        repositories[repositoryID] = bucket
        globalDefaults.worktreeVisualIdentitiesByRepositoryID = repositories
        objectWillChange.send()
        if commit {
            save()
        }
        // Label only. Color, icon, marker style, and `updatedAt` cannot change any oversight row's
        // location text, so they must not schedule a repaint. Fired from the live assignment rather
        // than from `save()`: presentation follows memory, and a revert emits its own refresh.
        if previousLabel != normalizedWorktreeVisualLabel(identity.label) {
            emit(.worktreeLocationLabelsChanged)
        }
    }

    private func normalizedWorktreeIdentityKey(_ value: String) -> String {
        AgentSessionSettingsSnapshot.normalizedWorktreeIdentityKey(value)
    }

    private func normalizedWorktreeVisualLabel(_ value: String?) -> String? {
        AgentSessionSettingsSnapshot.normalizedWorktreeOptionalValue(value)
    }

    private func normalizedWorktreeIconName(_ value: String?) -> String? {
        AgentSessionSettingsSnapshot.normalizedWorktreeOptionalValue(value)
    }

    private func normalizedWorktreeColorHex(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard Self.isValidWorktreeColorHex(trimmed) else {
            throw WorktreeVisualIdentityError.invalidColorHex(value)
        }
        return trimmed
    }

    package nonisolated static func isValidWorktreeColorHex(_ value: String) -> Bool {
        let scalars = Array(value.unicodeScalars)
        guard scalars.count == 7, scalars.first == "#" else { return false }
        return scalars.dropFirst().allSatisfy { scalar in
            (48 ... 57).contains(scalar.value)
                || (65 ... 70).contains(scalar.value)
                || (97 ... 102).contains(scalar.value)
        }
    }

    private static func deterministicWorktreeColorHex(repositoryID: String, worktreeID: String) -> String {
        AgentSessionSettingsSnapshot.deterministicWorktreeColorHex(repositoryID: repositoryID, worktreeID: worktreeID)
    }

    /// Publishes `objectWillChange` when `globalDefaults` changed and persists if `commit`.
    /// Centralizes the publish-on-mutate contract for the global-defaults surface (Context
    /// Builder agent, MCP role overrides) so any change propagates to every observing window;
    /// route all `globalDefaults` mutations through here.
    package func persistGlobalDefaultsChange(before: GlobalDefaults, commit: Bool) {
        // Direct `globalDefaults` writers (the legacy Context Builder selection setters, reached
        // from `app_settings` and window settings) bypass profile normalization. Normalization
        // only *masks* a pin whose model no longer matches, so the stale bucket would survive in
        // backing state and resurrect if the user later switched back to that model. Re-derive
        // the buckets through the profile, which is the single owner of the coherence rule —
        // rather than restating that rule here.
        let coherent = globalAgentModelsProfile()
        globalDefaults.mcpAgentRoleModelParameters = coherent.mcpAgentRoleModelParameters
        globalDefaults.contextBuilderModelParametersByAgent = coherent.contextBuilderModelParametersByAgent
        if before != globalDefaults {
            objectWillChange.send()
        }
        if commit {
            save()
        }
    }

    // MARK: - Global Context Builder Agent Selection (Single Source of Truth)

    /// Returns the raw persisted global Context Builder selection without synthesizing a fallback.
    /// Startup restoration needs to distinguish a real saved value from the catalog's historical
    /// Claude Code / Opus default so it can validate availability and use a fallback instead.
    package func persistedGlobalContextBuilderAgentSelection() -> (agentRaw: String?, modelRaw: String?) {
        guard let agentRaw = globalDefaults.discoverAgentRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !agentRaw.isEmpty
        else {
            return (nil, nil)
        }
        let modelRaw = globalDefaults.discoverModelsByAgent?[agentRaw]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (agentRaw, modelRaw?.isEmpty == false ? modelRaw : nil)
    }

    // MARK: - Helper Methods

    // MARK: - Global MCP Agent Role Defaults (Single Source of Truth)

    /// Returns global MCP Agent Mode role-default overrides.
    /// nil means all roles use the recommended defaults.
    package func globalMCPAgentRoleOverrides() -> [String: String]? {
        normalizedRoleOverrides(globalDefaults.mcpAgentRoleOverrides)
    }

    private func normalizedRoleOverrides(_ overrides: [String: String]?) -> [String: String]? {
        Self.normalizedMCPAgentRoleOverrides(overrides)
    }

    private static func normalizedMCPAgentRoleOverrides(_ overrides: [String: String]?) -> [String: String]? {
        guard let overrides else { return nil }
        let normalized = overrides.reduce(into: [String: String]()) { result, entry in
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { return }
            result[key] = value
        }
        return normalized.isEmpty ? nil : normalized
    }

    private func agentModelsProfile(for scope: AgentModelsEditingScope) -> AgentModelsSettingsProfile {
        switch scope {
        case .global:
            globalAgentModelsProfile()
        case let .workspace(workspaceID):
            workspaceAgentModelsProfile(for: workspaceID)
                ?? effectiveAgentModelsProfile(workspaceID: workspaceID)
        }
    }

    private func updateAgentModelsProfile(
        scope: AgentModelsEditingScope,
        contextBuilderWriteIntent: ContextBuilderSettingsWriteIntent = .preserveExistingOwnership,
        _ mutation: (inout AgentModelsSettingsProfile) -> Void
    ) {
        switch scope {
        case .global:
            var profile = globalAgentModelsProfile()
            mutation(&profile)
            setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: contextBuilderWriteIntent)
        case let .workspace(workspaceID):
            var settings = agentModelsSettingsByWorkspaceID[workspaceID] ?? WorkspaceAgentModelsSettings(
                inheritanceMode: .useWorkspaceOverrides,
                profile: globalAgentModelsProfile()
            )
            settings.inheritanceMode = .useWorkspaceOverrides
            let oldProfile = settings.profile
            var profile = settings.profile ?? globalAgentModelsProfile()
            mutation(&profile)
            let normalized = normalizedAgentModelsProfile(profile)
            settings.profile = normalized
            agentModelsSettingsByWorkspaceID[workspaceID] = settings
            recordAgentModelsProfileWriteDiagnostic(
                scope: .workspace,
                workspaceID: workspaceID,
                oldProfile: oldProfile,
                newProfile: normalized,
                attemptedProfile: profile
            )
            save()
            postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
        }
    }

    private func normalizedAgentModelsProfile(_ profile: AgentModelsSettingsProfile) -> AgentModelsSettingsProfile {
        var normalized = AgentModelsSettingsProfile(
            planningModelRaw: profile.planningModelRaw,
            modelGuidance: profile.modelGuidance,
            additionalOracleModelRaws: profile.additionalOracleModelRaws,
            oracleReconciliationGuidance: profile.oracleReconciliationGuidance,
            agentRepromptGuidance: profile.agentRepromptGuidance,
            agentRepromptModelRaw: profile.agentRepromptModelRaw,
            agentRepromptMode: profile.agentRepromptMode,
            agentRepromptIncludesRecentChat: profile.agentRepromptIncludesRecentChat,
            preferredComposeModelRaw: profile.preferredComposeModelRaw,
            syncChatModelWithOracle: profile.syncChatModelWithOracle,
            contextBuilderAgentRaw: profile.contextBuilderAgentRaw,
            contextBuilderModelsByAgent: profile.contextBuilderModelsByAgent,
            mcpAgentRoleOverrides: profile.mcpAgentRoleOverrides,
            restrictMCPAgentDiscoveryToRoleLabels: profile.restrictMCPAgentDiscoveryToRoleLabels,
            mcpAgentRoleModelParameters: profile.mcpAgentRoleModelParameters,
            contextBuilderModelParametersByAgent: profile.contextBuilderModelParametersByAgent
        )
        if let invalidReason = invalidSynchronizedProfileReason(normalized) {
            invalidAgentModelsProfileAssertion(
                "Invalid sync-enabled Agent Models profile (\(invalidReason)): planning and compose must be equal and nonblank"
            )
            normalized.syncChatModelWithOracle = false
        }
        return normalized
    }

    private enum ProfileDiagnosticScope: String {
        case global
        case workspace
    }

    private func recordAgentModelsProfileWriteDiagnostic(
        scope: ProfileDiagnosticScope,
        workspaceID: UUID?,
        oldProfile: AgentModelsSettingsProfile?,
        newProfile: AgentModelsSettingsProfile,
        attemptedProfile: AgentModelsSettingsProfile? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line,
        function: StaticString = #function
    ) {
        let invalidSyncTuple = attemptedProfile.flatMap { invalidSynchronizedProfileReason($0) }
            ?? invalidSynchronizedProfileReason(newProfile)
        let workspaceSuffix = workspaceID.map { ".\($0.uuidString)" } ?? ""
        recordSettingsWriteDiagnostic(
            key: "agentModelsProfile.\(scope.rawValue)\(workspaceSuffix)",
            oldValue: agentModelsProfileDiagnosticValue(oldProfile),
            newValue: agentModelsProfileDiagnosticValue(newProfile),
            commit: true,
            reason: invalidSyncTuple.map { "agent_models.profile.invalid_sync.\($0)" }
                ?? "agent_models.profile.\(scope.rawValue)",
            fileID: fileID,
            line: line,
            function: function
        )
    }

    private func invalidSynchronizedProfileReason(_ profile: AgentModelsSettingsProfile) -> String? {
        guard profile.syncChatModelWithOracle else { return nil }
        switch (profile.planningModelRaw, profile.preferredComposeModelRaw) {
        case (nil, nil):
            return "both_blank"
        case (nil, _), (_, nil):
            return "one_blank"
        case let (planning?, compose?) where planning != compose:
            return "divergent"
        default:
            return nil
        }
    }

    private func agentModelsProfileDiagnosticValue(_ profile: AgentModelsSettingsProfile?) -> String? {
        guard let profile else { return nil }
        let contextBuilderModelRaw = profile.contextBuilderAgentRaw.flatMap { profile.contextBuilderModelsByAgent?[$0] }
        return [
            "planning=\(profile.planningModelRaw ?? "nil")",
            "additionalOracles=\(profile.additionalOracleModelRaws.joined(separator: ","))",
            "compose=\(profile.preferredComposeModelRaw ?? "nil")",
            "sync=\(profile.syncChatModelWithOracle)",
            "contextBuilder=\(profile.contextBuilderAgentRaw ?? "nil"):\(contextBuilderModelRaw ?? "nil")",
            "roleOverrides=\(profile.mcpAgentRoleOverrides?.count ?? 0)",
            "restrictRoleDiscovery=\(profile.restrictMCPAgentDiscoveryToRoleLabels)"
        ].joined(separator: ";")
    }

    package func postAgentModelsSettingsDidChange(scope: AgentModelsEditingScope) {
        emit(.agentModelsSettingsChanged(scope: scope))
    }

    // MARK: - Persistence

    private func load(notifyAgentModelsChanges: Bool = false) {
        let oldGlobalProfile = globalAgentModelsProfile()
        let oldWorkspaceSettings = agentModelsSettingsByWorkspaceID
        let fileStore = beginSynchronousPersistence()
        let fileExists = FileManager.default.fileExists(atPath: fileStore.fileURL.path)
        // A failed load records why saving is blocked; the fallback then supplies provisional defaults.
        let loadedExistingDocument = fileExists ? (try? fileStore.load()) : nil
        let document = loadedExistingDocument ?? fileStore.loadOrCreateDefault()
        let blockReason = fileStore.blockReason
        let needsSchemaVersionUpgrade = document.requiredSchemaVersion > document.schemaVersion
        copySettings = document.copySettings
        let migratedContextBuilderState = Self.migratingLegacyContextBuilderState(
            chatSettings: document.chatSettings,
            globalDefaults: document.globalDefaults,
            scalarPreferences: Self.resolvedPreferences(document)
        )
        chatSettings = migratedContextBuilderState.chatSettings
        agentModelsSettingsByWorkspaceID = document.agentModelsSettings
        globalDefaults = migratedContextBuilderState.globalDefaults
        scalarPreferences = migratedContextBuilderState.scalarPreferences
        let seededFileSystemDefaults = Self.seedFileSystemGlobalIgnoreDefaults(in: &scalarPreferences)
        let disabledInvalidSync = disableInvalidLoadedAgentModelsSyncState()
        refreshOptionalFeatures()
        refreshSessionSettings()
        persistenceBlockReason = blockReason
        if persistenceBlockReason == nil,
           migratedContextBuilderState.didChange
           || seededFileSystemDefaults
           || disabledInvalidSync
           || needsSchemaVersionUpgrade
        {
            saveStartupMigration(includeModelSelectionRepair: disabledInvalidSync)
        }
        if notifyAgentModelsChanges {
            postInstalledAgentModelsChanges(
                oldGlobalProfile: oldGlobalProfile,
                oldWorkspaceSettings: oldWorkspaceSettings
            )
        }
    }

    /// User-initiated recovery when `persistenceBlockReason` is non-nil. The file store backs
    /// up the offending on-disk file, writes the current in-memory settings as a fresh
    /// current-schema document, and clears the block on success. A failed replacement keeps
    /// the current in-memory document and the file store's blocked state intact.
    /// Returns true only when recovery completed successfully.
    @discardableResult
    package func recoverBlockedPersistenceAfterBackup() -> Bool {
        let requestedReason = persistenceBlockReason
        let fileStore = beginSynchronousPersistence()
        let currentReason = fileStore.blockReason
        guard let currentReason, currentReason == requestedReason else {
            // A queued save may have cleared or changed the block while recovery waited.
            updatePersistenceBlockReason(currentReason)
            return currentReason == nil
        }
        let recovered = fileStore.performUserInitiatedRecovery(replacementDocument: makeDocument())
        let blockReason = fileStore.blockReason
        objectWillChange.send()
        if recovered {
            load(notifyAgentModelsChanges: true)
        } else {
            // Recovery may have moved the original file before its replacement write failed.
            // Do not reload a missing primary file: that would install and persist defaults.
            // Keep the live document intact and surface the store's actionable blocked state so
            // the user can retry the intended settings after fixing the underlying failure.
            persistenceBlockReason = blockReason
        }
        return recovered
    }

    /// User-initiated compatible import from a blocked newer/different-schema settings file.
    /// The file store backs up the original, writes a current-schema document containing only
    /// CE-known fields, then this store reloads those imported settings.
    @discardableResult
    package func importBlockedPersistenceAfterBackup() -> Bool {
        let fileStore = beginSynchronousPersistence()
        let imported = fileStore.performUserInitiatedCompatibleImport()
        let blockReason = fileStore.blockReason
        objectWillChange.send()
        if imported {
            load(notifyAgentModelsChanges: true)
        } else {
            persistenceBlockReason = blockReason
        }
        return imported
    }

    /// Retries writing the current in-memory settings after a transient save failure, without
    /// backing up or resetting the user's settings. Returns true when persistence is unblocked.
    @discardableResult
    package func retryBlockedPersistenceSave() -> Bool {
        // Reload is an explicit, separate action: never overwrite another writer or
        // persist provisional defaults through the generic save retry.
        let fileStore = beginSynchronousPersistence()
        let blockReason = fileStore.blockReason
        guard blockReason != .changedOnDisk,
              blockReason != .missingOnDisk,
              blockReason != .loadFailed
        else {
            updatePersistenceBlockReason(blockReason)
            return false
        }
        if fileStore.hasPendingStartupMigration {
            return persist {
                try $0.retryStartupMigrationPreservingUnknownFields(makeDocument())
            }
        }
        return save()
    }

    @discardableResult
    package func reloadFromDisk() -> Bool {
        let fileStore = beginSynchronousPersistence()
        do {
            let oldGlobalProfile = globalAgentModelsProfile()
            let oldWorkspaceSettings = agentModelsSettingsByWorkspaceID
            let document = try fileStore.load()
            let blockReason = fileStore.blockReason
            let needsSchemaVersionUpgrade = document.requiredSchemaVersion > document.schemaVersion
            objectWillChange.send()
            copySettings = document.copySettings
            let migratedContextBuilderState = Self.migratingLegacyContextBuilderState(
                chatSettings: document.chatSettings,
                globalDefaults: document.globalDefaults,
                scalarPreferences: Self.resolvedPreferences(document)
            )
            chatSettings = migratedContextBuilderState.chatSettings
            agentModelsSettingsByWorkspaceID = document.agentModelsSettings
            globalDefaults = migratedContextBuilderState.globalDefaults
            scalarPreferences = migratedContextBuilderState.scalarPreferences
            let seededFileSystemDefaults = Self.seedFileSystemGlobalIgnoreDefaults(in: &scalarPreferences)
            let disabledInvalidSync = disableInvalidLoadedAgentModelsSyncState()
            refreshOptionalFeatures()
            refreshSessionSettings()
            persistenceBlockReason = blockReason
            if persistenceBlockReason == nil,
               migratedContextBuilderState.didChange
               || seededFileSystemDefaults
               || disabledInvalidSync
               || needsSchemaVersionUpgrade
            {
                saveStartupMigration(includeModelSelectionRepair: disabledInvalidSync)
            }
            postInstalledAgentModelsChanges(
                oldGlobalProfile: oldGlobalProfile,
                oldWorkspaceSettings: oldWorkspaceSettings
            )
            return true
        } catch {
            print("⚠️ Failed to reload global settings JSON at \(fileStore.fileURL.path): \(error)")
            persistenceBlockReason = fileStore.blockReason
            return false
        }
    }

    /// Disables invalid persisted sync flags without changing either stored model raw.
    /// This runs only after a document has passed the file store's schema/lineage checks;
    /// callers decide whether that compatible load may be repaired on disk.
    @discardableResult
    private func disableInvalidLoadedAgentModelsSyncState() -> Bool {
        var changed = false

        if var modelSelection = scalarPreferences.modelSelection,
           modelSelection.syncChatModelWithOracle == true,
           !Self.isValidSynchronizedModelTuple(
               planning: modelSelection.planningModel,
               compose: modelSelection.preferredComposeModel
           )
        {
            modelSelection.syncChatModelWithOracle = false
            scalarPreferences.modelSelection = modelSelection
            changed = true
        }

        for workspaceID in agentModelsSettingsByWorkspaceID.keys {
            guard var settings = agentModelsSettingsByWorkspaceID[workspaceID],
                  var profile = settings.profile,
                  invalidSynchronizedProfileReason(profile) != nil
            else {
                continue
            }
            profile.syncChatModelWithOracle = false
            settings.profile = profile
            agentModelsSettingsByWorkspaceID[workspaceID] = settings
            changed = true
        }

        return changed
    }

    private func postInstalledAgentModelsChanges(
        oldGlobalProfile: AgentModelsSettingsProfile,
        oldWorkspaceSettings: [UUID: WorkspaceAgentModelsSettings]
    ) {
        if oldGlobalProfile != globalAgentModelsProfile() {
            postAgentModelsSettingsDidChange(scope: .global)
        }
        let workspaceIDs = Set(oldWorkspaceSettings.keys).union(agentModelsSettingsByWorkspaceID.keys)
        for workspaceID in workspaceIDs.sorted(by: { $0.uuidString < $1.uuidString })
            where oldWorkspaceSettings[workspaceID] != agentModelsSettingsByWorkspaceID[workspaceID]
        {
            postAgentModelsSettingsDidChange(scope: .workspace(workspaceID))
        }
    }

    private static func seedFileSystemGlobalIgnoreDefaults(
        in scalarPreferences: inout GlobalScalarPreferences
    ) -> Bool {
        var fileSystemSettings = scalarPreferences.fileSystem ?? GlobalScalarPreferences.FileSystemSettings()
        guard fileSystemSettings.globalIgnoreDefaults == nil else { return false }
        fileSystemSettings.globalIgnoreDefaults = IgnoreSettingsDefaults.canonicalGlobalIgnoreDefaults
        scalarPreferences.fileSystem = fileSystemSettings
        return true
    }

    private static func migratingLegacyContextBuilderState(
        chatSettings: [UUID: ChatGlobalSettings],
        globalDefaults: GlobalDefaults,
        scalarPreferences: GlobalScalarPreferences
    ) -> (
        chatSettings: [UUID: ChatGlobalSettings],
        globalDefaults: GlobalDefaults,
        scalarPreferences: GlobalScalarPreferences,
        didChange: Bool
    ) {
        var migratedGlobalDefaults = globalDefaults
        if migratedGlobalDefaults.discoverAgentRaw == nil,
           let legacySelection = legacyContextBuilderSelection(
               chatSettings: chatSettings,
               globalDefaults: globalDefaults
           )
        {
            migratedGlobalDefaults.discoverAgentRaw = legacySelection.agentRaw
            if migratedGlobalDefaults.discoverModelsByAgent?[legacySelection.agentRaw] == nil,
               let modelRaw = legacySelection.modelRaw
            {
                if migratedGlobalDefaults.discoverModelsByAgent == nil {
                    migratedGlobalDefaults.discoverModelsByAgent = [:]
                }
                migratedGlobalDefaults.discoverModelsByAgent?[legacySelection.agentRaw] = modelRaw
            }
            migratedGlobalDefaults.didUserSetDiscoverAgentDefaults = true
        }
        migratedGlobalDefaults.contextBuilderAgentRaw = nil

        var migratedScalarPreferences = scalarPreferences
        if migratedScalarPreferences.contextBuilder == nil {
            let behavior = legacyContextBuilderBehaviorSettings(chatSettings: chatSettings)
            migratedScalarPreferences.contextBuilder = GlobalScalarPreferences.ContextBuilderSettings(
                contextTokenBudget: behavior.contextTokenBudget,
                analysisTokenBudget: ContextBuilderDefaults.normalizedAnalysisTokenBudget(behavior.analysisTokenBudget),
                enhancementMode: behavior.enhancementMode.rawValue,
                questionTimeoutSeconds: behavior.questionTimeoutSeconds,
                allowUIClarifyingQuestions: behavior.allowUIClarifyingQuestions,
                allowMCPClarifyingQuestions: behavior.allowMCPClarifyingQuestions,
                followUpAnalysisEnabled: behavior.followUpAnalysisEnabled
            )
        }
        if let analysisTokenBudget = migratedScalarPreferences.contextBuilder?.analysisTokenBudget {
            migratedScalarPreferences.contextBuilder?.analysisTokenBudget =
                ContextBuilderDefaults.normalizedAnalysisTokenBudget(analysisTokenBudget)
        }

        let migratedChatSettings = removingLegacyWorkspaceContextBuilderState(from: chatSettings)
        return (
            migratedChatSettings,
            migratedGlobalDefaults,
            migratedScalarPreferences,
            migratedChatSettings != chatSettings
                || migratedGlobalDefaults != globalDefaults
                || migratedScalarPreferences != scalarPreferences
        )
    }

    private static func legacyContextBuilderBehaviorSettings(
        chatSettings: [UUID: ChatGlobalSettings]
    ) -> ContextBuilderBehaviorSettings {
        let orderedSettings = chatSettings.sorted { $0.key.uuidString < $1.key.uuidString }
        let enhancementMode = orderedSettings.lazy.compactMap { entry -> PromptEnhancementMode? in
            guard let rawValue = entry.value.discoveryEnhancementMode else { return nil }
            guard let mode = PromptEnhancementMode(rawValue: rawValue) else {
                print(
                    "⚠️ Ignoring invalid legacy Context Builder enhancement mode for workspace "
                        + "\(entry.key.uuidString)"
                )
                return nil
            }
            return mode
        }.first

        return ContextBuilderBehaviorSettings(
            contextTokenBudget: orderedSettings.lazy.compactMap(\.value.discoveryTokenBudget).first
                ?? ContextBuilderDefaults.contextTokenBudget,
            analysisTokenBudget: orderedSettings.lazy.compactMap(\.value.discoveryPlanTokenBudget).first
                ?? ContextBuilderDefaults.analysisTokenBudget,
            enhancementMode: enhancementMode ?? ContextBuilderDefaults.enhancementMode,
            questionTimeoutSeconds: orderedSettings.lazy.compactMap(\.value.discoveryQuestionTimeoutSeconds).first
                ?? ContextBuilderDefaults.questionTimeoutSeconds,
            allowUIClarifyingQuestions: orderedSettings.lazy.compactMap(\.value.discoveryAllowClarifyingQuestions).first
                ?? ContextBuilderDefaults.allowUIClarifyingQuestions,
            allowMCPClarifyingQuestions: orderedSettings.lazy
                .compactMap(\.value.discoveryAllowClarifyingQuestionsForMCP).first
                ?? ContextBuilderDefaults.allowMCPClarifyingQuestions,
            followUpAnalysisEnabled: orderedSettings.lazy.compactMap(\.value.discoveryAutoGeneratePlan).first
                ?? ContextBuilderDefaults.followUpAnalysisEnabled
        )
    }

    private static func legacyContextBuilderSelection(
        chatSettings: [UUID: ChatGlobalSettings],
        globalDefaults: GlobalDefaults
    ) -> (agentRaw: String, modelRaw: String?)? {
        let orderedSettings = chatSettings
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map(\.value)

        if let agentRaw = validLegacyAgentRaw(globalDefaults.contextBuilderAgentRaw) {
            let modelRaw = orderedSettings.lazy
                .compactMap { legacyModelRaw(for: agentRaw, in: $0) }
                .first
            return (agentRaw, modelRaw)
        }

        for settings in orderedSettings {
            if settings.didUserSetContextBuilderDefaults != false,
               let agentRaw = validLegacyAgentRaw(settings.contextBuilderAgentRaw)
            {
                return (agentRaw, legacyModelRaw(for: agentRaw, in: settings))
            }
            if settings.didUserSetDiscoverAgentDefaults != false,
               let agentRaw = validLegacyAgentRaw(settings.lastUsedDiscoverAgentRaw)
            {
                return (agentRaw, legacyModelRaw(for: agentRaw, in: settings))
            }
        }
        return nil
    }

    private static func validLegacyAgentRaw(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return SettingsAgentKind(rawValue: trimmed)?.rawValue
    }

    private static func legacyModelRaw(
        for agentRaw: String,
        in settings: ChatGlobalSettings
    ) -> String? {
        if validLegacyAgentRaw(settings.contextBuilderAgentRaw) == agentRaw,
           let modelRaw = nonEmptyTrimmed(settings.contextBuilderAgentModelRaw)
        {
            return modelRaw
        }
        return nonEmptyTrimmed(settings.lastUsedDiscoverModelsByAgent?[agentRaw])
    }

    private static func nonEmptyTrimmed(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func removingLegacyWorkspaceContextBuilderState(
        from settingsByWorkspaceID: [UUID: ChatGlobalSettings]
    ) -> [UUID: ChatGlobalSettings] {
        settingsByWorkspaceID.mapValues { settings in
            var settings = settings
            settings.lastUsedDiscoverAgentRaw = nil
            settings.lastUsedDiscoverModelsByAgent = nil
            settings.discoveryTokenBudget = nil
            settings.discoveryEnhancementMode = nil
            settings.discoveryAutoGeneratePlan = nil
            settings.discoveryAllowClarifyingQuestions = nil
            settings.discoveryAllowClarifyingQuestionsForMCP = nil
            settings.discoveryQuestionTimeoutSeconds = nil
            settings.discoveryPlanTokenBudget = nil
            settings.contextBuilderAgentRaw = nil
            settings.contextBuilderAgentModelRaw = nil
            settings.didUserSetDiscoverAgentDefaults = nil
            settings.didUserSetContextBuilderDefaults = nil
            settings.didAutoApplyRecommendationsAt = nil
            return settings
        }
    }

    private nonisolated func resolvedSyncChatModelWithOracleFromCurrentPreferences() -> Bool {
        let selection = values.scalars.modelSelection
        let planning = selection?.planningModel
        let compose = selection?.preferredComposeModel
        if let stored = selection?.syncChatModelWithOracle {
            return stored && Self.isValidSynchronizedModelTuple(planning: planning, compose: compose)
        }
        return Self.isValidSynchronizedModelTuple(planning: planning, compose: compose)
    }

    private nonisolated static func isValidSynchronizedModelTuple(planning: String?, compose: String?) -> Bool {
        guard let planning = trimmedNonEmptyModelRaw(planning),
              let compose = trimmedNonEmptyModelRaw(compose)
        else {
            return false
        }
        return planning == compose
    }

    private nonisolated static func trimmedNonEmptyModelRaw(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    private func syncSiblingReason(from reason: String?) -> String? {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return "\(trimmed).sync_sibling"
    }

    private func syncSnapReason(from reason: String?) -> String? {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return "\(trimmed).snap_to_planning"
    }

    private func makeDocument() -> GlobalSettingsDocument {
        GlobalSettingsDocument(
            copySettings: copySettings,
            chatSettings: chatSettings,
            agentModelsSettings: agentModelsSettingsByWorkspaceID,
            globalDefaults: globalDefaults,
            scalarPreferences: scalarPreferences
        )
    }

    @discardableResult
    private func saveStartupMigration(includeModelSelectionRepair: Bool) -> Bool {
        persist {
            try $0.saveStartupMigrationPreservingUnknownFields(
                makeDocument(),
                includeModelSelectionRepair: includeModelSelectionRepair
            )
        }
    }

    @discardableResult
    private func save() -> Bool {
        persist { try $0.save(makeDocument()) }
    }

    private func persist(_ operation: (GlobalSettingsFileStoring) throws -> Void) -> Bool {
        let fileStore = beginSynchronousPersistence()
        do {
            try operation(fileStore)
            updatePersistenceBlockReason(fileStore.blockReason)
            return true
        } catch {
            print("⚠️ Failed to save global settings JSON at \(fileStore.fileURL.path): \(error)")
            updatePersistenceBlockReason(fileStore.blockReason)
            return false
        }
    }

    private func beginSynchronousPersistence() -> GlobalSettingsFileStoring {
        if pendingProfileSave != nil {
            persistence.waitForSaves()
            // This operation supersedes any queued publication of an older result.
            pendingProfileSave = nil
        }
        return persistence.fileStore
    }

    private func completeProfileSave(id: UUID, blockReason: GlobalSettingsPersistenceBlockReason?) {
        guard pendingProfileSave?.id == id else { return }
        pendingProfileSave = nil
        updatePersistenceBlockReason(blockReason)
    }

    private func updatePersistenceBlockReason(_ blockReason: GlobalSettingsPersistenceBlockReason?) {
        if persistenceBlockReason != blockReason {
            persistenceBlockReason = blockReason
        }
    }

    package func freezeDeferredProfileSavesForTermination() {
        acceptsDeferredProfileSaves = false
    }

    /// Awaits admitted transactions within the app's existing quit deadline. A failed
    /// transaction retains the normal persistence block reason.
    package func settleDeferredProfileSavesForTermination() async {
        guard let pendingProfileSave else { return }
        await persistence.drain()
        completeProfileSave(id: pendingProfileSave.id, blockReason: persistence.fileStore.blockReason)
    }
}

/// The main actor is the sole submitter. Synchronous mutations drain the queue before
/// accessing transaction state, preserving their write-through contracts. Deferred writes
/// use the same transaction state. Snapshot reads are stateless and skip the queue.
private final class GlobalSettingsPersistence: @unchecked Sendable {
    let fileStore: GlobalSettingsFileStoring
    private let queue = DispatchQueue(label: "com.repoprompt.settings.profile-saves", qos: .userInitiated)

    init(fileStore: GlobalSettingsFileStoring) {
        self.fileStore = fileStore
    }

    @MainActor
    func enqueueSave(
        _ document: GlobalSettingsDocument,
        completion: @escaping @MainActor @Sendable (GlobalSettingsPersistenceBlockReason?) -> Void
    ) {
        queue.async { [self] in
            do {
                try fileStore.save(document)
            } catch {
                print("⚠️ Failed to save global settings JSON at \(fileStore.fileURL.path): \(error)")
            }
            let blockReason = fileStore.blockReason
            DispatchQueue.main.async { completion(blockReason) }
        }
    }

    @MainActor
    func waitForSaves() {
        queue.sync {}
    }

    @MainActor
    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
}
