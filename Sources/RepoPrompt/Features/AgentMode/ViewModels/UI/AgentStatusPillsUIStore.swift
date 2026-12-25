import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

struct AgentExecutionLocationProps: Equatable {
    let tabID: UUID
    let selection: AgentModeViewModel.InitialStartLocation
    let indicator: AgentWorktreeIndicator?
    let isInitialSelection: Bool
    let isEnabled: Bool
    let isOperationInProgress: Bool
    let requiresActiveRunConfirmation: Bool
    let disabledReason: String?
}

struct AgentKeepAlivePillProps: Equatable {
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    let enabled: Bool
    let requiresOversight: Bool
    let intervalSeconds: Int
}

/// Immutable value snapshot of live session state consumed by status pills, keep-alive,
/// Codex context window, and execution-location projections. Ready for `AgentSessionDirectory`.
struct AgentStatusPillsSessionSnapshot: Equatable {
    let tabID: UUID
    let sessionIdentity: ObjectIdentifier
    let activeAgentSessionID: UUID?
    let activeRunID: UUID?
    let persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity?
    let selectedWorkflow: AgentWorkflowDefinition?
    let selectedAgent: AgentProviderKind
    let runState: AgentSessionRunState
    let autoEditEnabled: Bool
    let hasLoadedPersistedState: Bool
    let operationAdmissionFailureMessage: String?
    let codexContextWindowSelection: CodexContextWindowPreferences.Selection?
    let permitsBoundOperationAndSave: Bool
    let periodicIdleWakeEnabled: Bool
    let periodicIdleWakeRequiresOversight: Bool
    let periodicIdleWakeIntervalSeconds: Int
    let isPreparingInitialWorktree: Bool
    let pendingInitialStartLocation: AgentModeViewModel.InitialStartLocation
    let executionLocationFailure: String?
    let defersProviderLockUntilSend: Bool
    let hasPendingHandoffPayload: Bool
    let hasSentFirstMessage: Bool
    let hasWorktreeBindings: Bool
    let isChangingExecutionLocation: Bool
    let isMCPControlledOrOriginated: Bool
    let parentSessionID: UUID?
    let hasEmptyIdleExecutionLocation: Bool

    init(
        tabID: UUID,
        sessionIdentity: ObjectIdentifier,
        activeAgentSessionID: UUID? = nil,
        activeRunID: UUID? = nil,
        persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity? = nil,
        selectedWorkflow: AgentWorkflowDefinition? = nil,
        selectedAgent: AgentProviderKind = .claudeCode,
        runState: AgentSessionRunState = .idle,
        autoEditEnabled: Bool = false,
        hasLoadedPersistedState: Bool = false,
        operationAdmissionFailureMessage: String? = nil,
        codexContextWindowSelection: CodexContextWindowPreferences.Selection? = nil,
        permitsBoundOperationAndSave: Bool = false,
        periodicIdleWakeEnabled: Bool = false,
        periodicIdleWakeRequiresOversight: Bool = false,
        periodicIdleWakeIntervalSeconds: Int = 0,
        isPreparingInitialWorktree: Bool = false,
        pendingInitialStartLocation: AgentModeViewModel.InitialStartLocation = .local,
        executionLocationFailure: String? = nil,
        defersProviderLockUntilSend: Bool = false,
        hasPendingHandoffPayload: Bool = false,
        hasSentFirstMessage: Bool = false,
        hasWorktreeBindings: Bool = false,
        isChangingExecutionLocation: Bool = false,
        isMCPControlledOrOriginated: Bool = false,
        parentSessionID: UUID? = nil,
        hasEmptyIdleExecutionLocation: Bool = true
    ) {
        self.tabID = tabID
        self.sessionIdentity = sessionIdentity
        self.activeAgentSessionID = activeAgentSessionID
        self.activeRunID = activeRunID
        self.persistentSessionBindingIdentity = persistentSessionBindingIdentity
        self.selectedWorkflow = selectedWorkflow
        self.selectedAgent = selectedAgent
        self.runState = runState
        self.autoEditEnabled = autoEditEnabled
        self.hasLoadedPersistedState = hasLoadedPersistedState
        self.operationAdmissionFailureMessage = operationAdmissionFailureMessage
        self.codexContextWindowSelection = codexContextWindowSelection
        self.permitsBoundOperationAndSave = permitsBoundOperationAndSave
        self.periodicIdleWakeEnabled = periodicIdleWakeEnabled
        self.periodicIdleWakeRequiresOversight = periodicIdleWakeRequiresOversight
        self.periodicIdleWakeIntervalSeconds = periodicIdleWakeIntervalSeconds
        self.isPreparingInitialWorktree = isPreparingInitialWorktree
        self.pendingInitialStartLocation = pendingInitialStartLocation
        self.executionLocationFailure = executionLocationFailure
        self.defersProviderLockUntilSend = defersProviderLockUntilSend
        self.hasPendingHandoffPayload = hasPendingHandoffPayload
        self.hasSentFirstMessage = hasSentFirstMessage
        self.hasWorktreeBindings = hasWorktreeBindings
        self.isChangingExecutionLocation = isChangingExecutionLocation
        self.isMCPControlledOrOriginated = isMCPControlledOrOriginated
        self.parentSessionID = parentSessionID
        self.hasEmptyIdleExecutionLocation = hasEmptyIdleExecutionLocation
    }
}

struct AgentCodexWindowProps: Equatable {
    let sessionIdentity: ObjectIdentifier
    let binding: AgentPersistentSessionBindingIdentity?
    let selection: CodexContextWindowPreferences.Selection?
    let isBusy: Bool

    init?(snapshot: AgentStatusPillsSessionSnapshot) {
        guard snapshot.selectedAgent == .codexExec, snapshot.hasLoadedPersistedState,
              snapshot.operationAdmissionFailureMessage == nil else { return nil }
        sessionIdentity = snapshot.sessionIdentity
        binding = snapshot.persistentSessionBindingIdentity
        selection = snapshot.codexContextWindowSelection
        isBusy = snapshot.runState.isActive
    }

    @MainActor
    init?(_ session: AgentTabSession) {
        self.init(snapshot: AgentStatusPillsUIStore.sessionSnapshot(for: session))
    }
}

struct AgentStatusPillsSnapshot: Equatable {
    let currentTabID: UUID?
    let selectedWorkflow: AgentWorkflowDefinition?
    let stagedSlashCommand: AgentStagedSlashCommandProps?
    let selectedAgent: AgentProviderKind
    let runState: AgentSessionRunState
    let autoEditEnabled: Bool
    let interviewFirst: Bool
    let executionLocation: AgentExecutionLocationProps?
    let activeAgentSessionID: UUID?
    let activeRunID: UUID?
    /// Cross-window oversight projection for the tab currently on screen.
    ///
    /// It lives in this snapshot so the pill row never has to observe the full view model; the link
    /// bridge owns the values and republishes them from authority change events.
    let monitor: AgentMonitorPillProps
    var codexWindow: AgentCodexWindowProps?
    var keepAlive: AgentKeepAlivePillProps?

    static let empty = AgentStatusPillsSnapshot(
        currentTabID: nil,
        selectedWorkflow: nil,
        stagedSlashCommand: nil,
        selectedAgent: .claudeCode,
        runState: .idle,
        autoEditEnabled: ApplyEditsApprovalStore.globalDefaultAutoEditEnabled(),
        interviewFirst: false,
        executionLocation: nil,
        activeAgentSessionID: nil,
        activeRunID: nil,
        monitor: .empty
    )
}

@MainActor
final class AgentStatusPillsUIStore: ObservableObject {
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    var screenUpdates = AgentWindowScreenUpdates()
    /// Declared here so that `@Published` doesn't redraw by itself; its own publishers stay immediate.
    nonisolated(unsafe) let objectWillChange = ObservableObjectPublisher()
    @Published private(set) var snapshot: AgentStatusPillsSnapshot
    @Published private(set) var revision: UInt64 = 0

    init(snapshot: AgentStatusPillsSnapshot = .empty) {
        self.snapshot = snapshot
    }

    static func sessionSnapshot(for session: AgentTabSession) -> AgentStatusPillsSessionSnapshot {
        AgentStatusPillsSessionSnapshot(
            tabID: session.tabID,
            sessionIdentity: ObjectIdentifier(session),
            activeAgentSessionID: session.activeAgentSessionID,
            activeRunID: session.runID,
            persistentSessionBindingIdentity: session.persistentSessionBindingIdentity,
            selectedWorkflow: session.selectedWorkflow,
            selectedAgent: session.selectedAgent,
            runState: session.runState,
            autoEditEnabled: session.autoEditEnabled,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            operationAdmissionFailureMessage: session.operationAdmissionFailureMessage,
            codexContextWindowSelection: session.codexContextWindowSelection,
            permitsBoundOperationAndSave: session.permitsBoundOperationAndSave,
            periodicIdleWakeEnabled: session.oversight.periodicIdleWakeEnabled,
            periodicIdleWakeRequiresOversight: session.oversight.periodicIdleWakeRequiresOversight,
            periodicIdleWakeIntervalSeconds: session.oversight.periodicIdleWakeIntervalSeconds,
            isPreparingInitialWorktree: session.isPreparingInitialWorktree,
            pendingInitialStartLocation: session.pendingInitialStartLocation,
            executionLocationFailure: session.pendingHandoff.executionLocationFailure,
            defersProviderLockUntilSend: session.pendingHandoff.defersProviderLockUntilSend,
            hasPendingHandoffPayload: session.pendingHandoff.hasPayload,
            hasSentFirstMessage: session.hasSentFirstMessage,
            hasWorktreeBindings: !session.worktreeBindings.isEmpty,
            isChangingExecutionLocation: session.isChangingExecutionLocation,
            isMCPControlledOrOriginated: session.mcpControlContext != nil || session.isMCPOriginated,
            parentSessionID: session.parentSessionID,
            hasEmptyIdleExecutionLocation: session.hasEmptyIdleExecutionLocation
        )
    }

    func update(_ nextSnapshot: AgentStatusPillsSnapshot) {
        guard snapshot != nextSnapshot else {
            #if DEBUG
                perfRecorder.recordStoreUpdate("statusPills", published: false)
            #endif
            return
        }
        screenUpdates.redraw(objectWillChange)
        snapshot = nextSnapshot
        revision &+= 1
        #if DEBUG
            perfRecorder.recordStoreUpdate(
                "statusPills",
                published: true,
                details: [
                    "revision": String(revision),
                    "runState": String(describing: snapshot.runState),
                    "tabID": perfRecorder.shortID(snapshot.currentTabID)
                ]
            )
        #endif
    }
}
