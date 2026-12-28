import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts

/// Why a run ended before its first turn when nobody pressed Stop.
enum AgentRunStartEndReason: String, CaseIterable {
    case taskCancelled = "task-cancelled"
    case chatOwnerChanged = "chat-owner-changed"
    case sendWithdrawn = "send-withdrawn"
    case hostResourcesChanged = "host-resources-changed"
    case workspaceChanged = "workspace-changed"
    case inputChanged = "input-changed"
    /// Every shared check still passes, so one of the provider's own checks refused.
    case providerSetupChanged = "provider-setup-changed"

    /// Shown in the chat and in the overseer's run result.
    var message: String {
        let cause = switch self {
        case .taskCancelled: "the app cancelled it"
        case .chatOwnerChanged: "the chat was reloaded or moved"
        case .sendWithdrawn: "the request to send it was withdrawn"
        case .hostResourcesChanged: "the chat's project or connection changed"
        case .workspaceChanged: "the workspace changed while the agent was starting"
        case .inputChanged: "the files or context for the message changed"
        case .providerSetupChanged: "the agent's setup changed while it was starting"
        }
        return "This run ended before it began because \(cause). Your message wasn't sent. Please send it again."
    }

    init?(message: String) {
        guard let reason = Self.allCases.first(where: { $0.message == message }) else { return nil }
        self = reason
    }
}

/// Immutable paths captured for one admitted request. This does not elect a writer, refresh
/// a workspace, or authorize a send; native owners retain their own Stop/attempt/controller fences.
@AgentSessionActor
struct AgentProviderLaunchInput {
    typealias DispatchFence = AgentDispatchFence

    let origin: AgentSessionRuntimeStore.Command
    private let stopFence: AgentRunStartStopFence
    private let codex: Result<CodexRuntimeWorkspacePaths, Error>
    private let claude: String?
    private let workspace: AgentRunWorkspaceInput
    private let bindings: [AgentSessionWorktreeBinding]
    private let resourcesAreCurrent: @AgentSessionActor () -> Bool
    private let validateResources: (@AgentSessionActor () async -> Bool)?
    private(set) var dispatchObservation: AgentRunDispatchObservation?
    private(set) var dispatchFence: DispatchFence?
    /// The message this start would send. A start refused before its first turn gives it back.
    private(set) var opening: AgentRunOpeningInput?
    private var inputSources: [AgentSessionProviderInputRuntime.WorkspaceSource]
    private let capturedAt = ContinuousClock.now
    /// An Auto-wake carries no message from the user, so ending one early stays quiet in the chat.
    private var isAutoWake = false

    init(
        origin: AgentSessionRuntimeStore.Command,
        workspace: AgentRunWorkspaceInput, bindings: [AgentSessionWorktreeBinding],
        resourcesAreCurrent: @escaping @AgentSessionActor () -> Bool,
        validateResources: (@AgentSessionActor () async -> Bool)? = nil,
        inputSources: [AgentSessionProviderInputRuntime.WorkspaceSource] = []
    ) throws {
        self.origin = origin
        stopFence = AgentRunStartStopFence(session: origin.writer.session)
        self.workspace = workspace
        self.bindings = bindings
        // Codex also validates the logical launch directory. Capture that result without
        // imposing Codex-only launch requirements on Claude's execution-directory request.
        codex = Result {
            try AgentWorktreeRuntimeWorkspaceResolver.codexRuntimeWorkspacePaths(
                bindings: bindings, fallbackWorkspacePath: workspace.fallbackWorkspacePath
            )
        }
        claude = try workspace.resolve(bindings: bindings)
        self.resourcesAreCurrent = resourcesAreCurrent
        self.validateResources = validateResources
        self.inputSources = inputSources
    }

    func isCurrent(for session: AgentTabSession) -> Bool {
        if dispatchFence?.isOperatorAnnouncement == true, session.selectedAgent == .codexExec {
            guard case let .success(paths) = codex, session.codexControllerWorkspacePaths ?? .uniform(nil) == paths else { return false }
        }
        return origin.writer.session === session && !Task.isCancelled && stopFence.permitsStart(of: session)
            && (try? origin.requireCurrent()) != nil && resourcesAreCurrent()
            && dispatchFence?.isCurrent() != false && inputSources.allSatisfy { $0.isCurrent() }
    }

    func validate(for session: AgentTabSession) async -> Bool {
        guard isCurrent(for: session) else { return false }
        if let revalidate = dispatchFence?.revalidate, await !revalidate() { return false }
        guard isCurrent(for: session) else { return false }
        if let validateResources, await !validateResources() { return false }
        guard isCurrent(for: session) else { return false }
        for source in inputSources {
            guard await source.validate(), isCurrent(for: session) else { return false }
        }
        return isCurrent(for: session)
    }

    /// Explains an unsent start that is about to be recorded as cancelled. It only reports; the
    /// refusal has already happened. Nil means the user pressed Stop, even during these checks.
    func endReason(for session: AgentTabSession, allowsStartup: Bool) async -> AgentRunStartEndReason? {
        guard origin.writer.session === session, origin.isCurrent else { return .chatOwnerChanged }
        guard stopFence.permitsStart(of: session) else { return nil }
        if Task.isCancelled { return .taskCancelled }
        guard allowsStartup, dispatchFence?.isCurrent() != false else { return .sendWithdrawn }
        if let revalidate = dispatchFence?.revalidate, await !revalidate() {
            guard stopFence.permitsStart(of: session) else { return nil }
            return .sendWithdrawn
        }
        guard resourcesAreCurrent() else { return .hostResourcesChanged }
        if let validateResources {
            let isValid = await validateResources()
            guard stopFence.permitsStart(of: session) else { return nil }
            guard isValid else { return .workspaceChanged }
        }
        for source in inputSources {
            let isValid = await source.validate()
            guard stopFence.permitsStart(of: session) else { return nil }
            guard isValid, source.isCurrent() else { return .inputChanged }
        }
        return .providerSetupChanged
    }

    /// Logs why an unsent start ended and returns the words to show, if any.
    func recordEndedStart(for session: AgentTabSession, runID: UUID?, allowsStartup: Bool = true) async -> String? {
        guard let reason = await endReason(for: session, allowsStartup: allowsStartup) else { return nil }
        AgentSessionLinkCatalogDiagnostics.runStartEnded(
            reason, sessionID: origin.identity.sessionID, runID: runID, elapsed: ContinuousClock.now - capturedAt
        )
        return isAutoWake || dispatchFence?.isOperatorAnnouncement == true ? nil : reason.message
    }

    func retainingInputSources(_ sources: [AgentSessionProviderInputRuntime.WorkspaceSource]) -> Self {
        var captured = self
        captured.inputSources.append(contentsOf: sources)
        return captured
    }

    func retainingDispatchAuthority(
        _ fence: DispatchFence?, observation: AgentRunDispatchObservation?, isAutoWake: Bool = false
    ) -> Self {
        var captured = self
        captured.isAutoWake = isAutoWake
        captured.dispatchFence = fence
        captured.dispatchObservation = observation
        return captured
    }

    func retainingOpening(_ opening: AgentRunOpeningInput?) -> Self {
        var captured = self
        captured.opening = opening
        return captured
    }

    func codexWorkspacePaths(for session: AgentTabSession) throws -> CodexRuntimeWorkspacePaths {
        guard isCurrent(for: session) else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        let captured = try codex.get()
        guard try AgentWorktreeRuntimeWorkspaceResolver.codexRuntimeWorkspacePaths(
            bindings: bindings, fallbackWorkspacePath: workspace.fallbackWorkspacePath
        ) == captured else { throw AgentHostWorkspaceResources.Failure.rootsChanged }
        return captured
    }

    func claudeWorkspacePath(for session: AgentTabSession) throws -> String? {
        guard isCurrent(for: session) else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        guard try workspace.resolve(bindings: bindings) == claude else { throw AgentHostWorkspaceResources.Failure.rootsChanged }
        return claude
    }
}
