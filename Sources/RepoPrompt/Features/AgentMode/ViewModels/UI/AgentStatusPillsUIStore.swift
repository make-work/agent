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

struct AgentModelRouterPillProps: Equatable {
    let isOn: Bool
    let isAvailable: Bool
    let isRouting: Bool
    let disabledReason: String?
    /// Usage balancing is independent of Jev; the router pill surfaces it as a badge.
    let routedModelDisplayName: String?
    var usageBalancing = false
}

struct AgentAutoEffortPillProps: Equatable {
    let isOn: Bool
    let isAvailable: Bool
    let isJudging: Bool
    let feedback: AutoEffortTurnFeedback?
}

struct AgentRepromptPillProps: Equatable {
    var enabledIntent = false
    var isOn = false
    var isAvailable = false
    var isPreparing = false
    var modelDisplayName: String?
    var unavailableReason: String?
    var dataDisclosure: [String] = []
    var configuredModels: [AIModel] = []
    var resolvedModel: AIModel?
    var modelSelectionRaw = ""
}

struct AgentKeepAlivePillProps: Equatable {
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    let enabled: Bool
    let requiresOversight: Bool
    let intervalSeconds: Int
}

struct AgentCodexWindowProps: Equatable {
    let sessionIdentity: ObjectIdentifier
    let binding: AgentPersistentSessionBindingIdentity?
    let selection: CodexContextWindowPreferences.Selection?
    let isBusy: Bool

    @MainActor
    init?(_ session: AgentTabSession) {
        guard session.selectedAgent == .codexExec, session.hasLoadedPersistedState,
              session.operationAdmissionFailureMessage == nil else { return nil }
        sessionIdentity = ObjectIdentifier(session)
        binding = session.persistentSessionBindingIdentity
        selection = session.codexContextWindowSelection
        isBusy = session.runState.isActive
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
    let modelRouter: AgentModelRouterPillProps
    let autoEffort: AgentAutoEffortPillProps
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
    var reprompt = AgentRepromptPillProps()

    static let empty = AgentStatusPillsSnapshot(
        currentTabID: nil,
        selectedWorkflow: nil,
        stagedSlashCommand: nil,
        selectedAgent: .claudeCode,
        runState: .idle,
        autoEditEnabled: ApplyEditsApprovalStore.globalDefaultAutoEditEnabled(),
        interviewFirst: false,
        modelRouter: AgentModelRouterPillProps(
            isOn: false,
            isAvailable: false,
            isRouting: false,
            disabledReason: "Configure Model Router in Settings.",
            routedModelDisplayName: nil
        ),
        autoEffort: AgentAutoEffortPillProps(
            isOn: false,
            isAvailable: false,
            isJudging: false,
            feedback: nil
        ),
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
