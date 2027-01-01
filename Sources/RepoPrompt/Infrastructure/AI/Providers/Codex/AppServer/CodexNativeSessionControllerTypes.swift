import Foundation
import OSLog
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext

actor CodexInboundStreamTaskStartGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

final class CodexHookTrustRecoveryRace: @unchecked Sendable {
    enum Outcome {
        case succeeded
        case failed(Error)
        case deadline
    }

    private let lock = NSLock()
    private var outcome: Outcome?
    private var continuation: CheckedContinuation<Outcome, Never>?

    func wait() async -> Outcome {
        lock.lock()
        if let outcome {
            lock.unlock()
            return outcome
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resolve(_ outcome: Outcome) {
        lock.lock()
        guard self.outcome == nil else {
            lock.unlock()
            return
        }
        self.outcome = outcome
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: outcome)
    }

    @discardableResult
    func resolveSucceeded(commit: () -> Void) -> Bool {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return false
        }
        commit()
        let resolved = Outcome.succeeded
        outcome = resolved
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: resolved)
        return true
    }
}

struct CodexTurnStartReceipt: Equatable {
    let provisionalSubmissionID: String
}

struct CodexTurnSteerReceipt: Equatable {
    let acceptedTurnID: String
}

struct CodexTurnInterruptReceipt: Equatable {
    let interruptedTurnID: String
}

enum CodexTurnSteerError: Error, LocalizedError, Equatable {
    case noActiveTurn(CodexAppServerClient.RequestFailure)
    case expectedTurnMismatch(
        expectedTurnID: String,
        actualTurnID: String?,
        failure: CodexAppServerClient.RequestFailure
    )
    case activeTurnNotSteerable(
        turnKind: String?,
        failure: CodexAppServerClient.RequestFailure
    )

    /// When returned by `steerUserTurn`, these cases are rejected RPCs, not ambiguous transport failures.
    var definitivelyRejectsInput: Bool {
        switch self {
        case .noActiveTurn, .expectedTurnMismatch, .activeTurnNotSteerable: true
        }
    }

    var errorDescription: String? {
        switch self {
        case let .noActiveTurn(failure):
            failure.message
        case let .expectedTurnMismatch(_, _, failure):
            failure.message
        case let .activeTurnNotSteerable(_, failure):
            failure.message
        }
    }
}

enum CodexTurnInterruptError: Error, LocalizedError, Equatable {
    case reconciliationFailed(expectedTurnID: String, authoritativeTurnID: String?)
    case noUniqueActiveTurn(authoritativeTurnID: String?, observedTurnIDs: [String])

    var errorDescription: String? {
        switch self {
        case let .reconciliationFailed(expectedTurnID, authoritativeTurnID):
            "Codex interrupt identity reconciliation failed: expected \(expectedTurnID), authoritative \(authoritativeTurnID ?? "nil")."
        case let .noUniqueActiveTurn(authoritativeTurnID, observedTurnIDs):
            "Codex interrupt identity reconciliation failed: authoritative \(authoritativeTurnID ?? "nil"), observed active turns \(observedTurnIDs)."
        }
    }
}

protocol CodexSessionControlling: AnyObject {
    var hasActiveThread: Bool { get }
    var currentSessionReference: CodexNativeSessionController.SessionRef? { get }
    func routingProcessID() async -> pid_t?
    var events: AsyncStream<CodexNativeSessionController.Event> { get }

    func ensureEventsStreamReady()
    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String
    ) async throws -> CodexNativeSessionController.SessionRef
    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?
    ) async throws -> CodexNativeSessionController.SessionRef
    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexNativeSessionController.SessionRef
    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        developerInstructions: String?,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexNativeSessionController.SessionRef
    func readThreadSnapshot(
        includeTurns: Bool,
        timeout: TimeInterval?
    ) async throws -> CodexNativeSessionController.ThreadSnapshot
    func readNativeToolProbeSnapshot(
        expectedTurnID: String,
        timeout: TimeInterval?
    ) async throws -> CodexNativeSessionController.ThreadSnapshot
    func outstandingBlockingNativeToolCallNames() async -> [String]
    func setThreadName(_ name: String, threadID: String?) async throws
    /// Complete permission-store I/O before the caller proves and releases provider input.
    func prepareUserTurnPermissions() async
    /// The alternate-style write must requalify released input on the session actor. A nil
    /// replacement keeps unprotected input unchanged; throwing cancels the second write.
    @AgentSessionActor func startUserTurnWithPreparedPermissions(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?,
        retryText: () throws -> String?
    ) async throws -> CodexTurnStartReceipt
    func startUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexTurnStartReceipt
    func steerUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        expectedTurnID: String
    ) async throws -> CodexTurnSteerReceipt
    func prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
        expectedCurrentTurnID: String,
        acceptedDispatchTurnID: String
    ) async -> Bool
    func interruptUserTurn(expectedTurnID: String) async throws -> CodexTurnInterruptReceipt
    func interruptUserTurn(expectedThreadID: String, expectedTurnID: String, answering receipt: CodexServerRequestReceipt) async throws -> CodexTurnInterruptReceipt
    func reconcileAndInterruptCurrentTurn() async throws -> CodexTurnInterruptReceipt
    func compactThread() async throws
    func getThreadGoal() async throws -> CodexNativeSessionController.ThreadGoal?
    func setThreadGoalObjective(_ objective: String) async throws -> CodexNativeSessionController.ThreadGoal
    func setThreadGoalStatus(_ status: CodexNativeSessionController.ThreadGoalStatus) async throws -> CodexNativeSessionController.ThreadGoal
    func clearThreadGoal() async throws -> Bool
    func listHooksForCurrentWorkspace() async throws -> CodexHookInventory
    func trustHooksForCurrentWorkspace(
        expectedCandidates: [CodexHookTrustCandidate],
        expectedInventoryFingerprint: String
    ) async throws -> CodexHookInventory
    func pendingTurnFailure(turnID: String?) async -> CodexNativeSessionController.TurnFailure?
    func acknowledgePendingTurnFailure(
        turnID: String?,
        failure: CodexNativeSessionController.TurnFailure
    ) async
    func cancelCurrentTurn() async
    func cleanupConversation(_ handle: ProviderConversationCleanupHandle, action: ProviderConversationCleanupAction) async -> ProviderConversationCleanupOutcome
    func shutdown() async
    /// Retain originating MCP cleanup through actual controller shutdown, not merely one turn.
    func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool
    func revokeComputerUseAutoApproval()
    /// False once Computer Use was switched off after this controller was made, even if it is on again.
    var computerUseStayedOn: Bool { get }
    @discardableResult
    func respondToServerRequest(receipt: CodexServerRequestReceipt, result: [String: Any]) async -> CodexServerResponseDelivery
}

/// Written means the originating transport accepted the response line, not that Codex acted on it.
enum CodexServerResponseDelivery: Equatable {
    case written
    case refused
    case failed
}

extension CodexSessionControlling {
    func prepareUserTurnPermissions() async {}

    @AgentSessionActor func startUserTurnWithPreparedPermissions(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?,
        retryText _: () throws -> String?
    ) async throws -> CodexTurnStartReceipt {
        try await startUserTurn(
            text: text, attachments: attachments, model: model,
            reasoningEffort: reasoningEffort, serviceTier: serviceTier
        )
    }

    /// Legacy/test controllers cannot silently accept an independently owned routing resource.
    func retainRoutingCleanup(_: MCPRunRoutingCleanupReceipt) -> Bool {
        false
    }

    func revokeComputerUseAutoApproval() {}

    var computerUseStayedOn: Bool {
        true
    }

    var currentSessionReference: CodexNativeSessionController.SessionRef? {
        nil
    }

    func routingProcessID() async -> pid_t? {
        nil
    }

    func outstandingBlockingNativeToolCallNames() async -> [String] {
        []
    }

    /// Whether Codex reports that this thread has no turn or native tool running. Throws when the
    /// thread cannot be read, which is never evidence that it is idle. All reads share `timeout`.
    func isVerifiedIdle(timeout: TimeInterval) async throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let snapshot = try await readThreadSnapshot(includeTurns: false, timeout: timeout)
        guard !snapshot.hasActiveTurn else { return false }
        switch snapshot.runtimeStatus {
        case .idle, .notLoaded:
            break
        case .systemError:
            // Codex also reports this for errors that leave the turn running, such as a rejected
            // steer, and then lists the live turn as interrupted. Only a newest turn that failed or
            // completed proves that nothing is running.
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            let detail = try await readThreadSnapshot(includeTurns: true, timeout: remaining)
            guard detail.runtimeStatus == .systemError, !detail.hasActiveTurn,
                  detail.newestTurnStatus == .failed || detail.newestTurnStatus == .completed
            else { return false }
        case .active, .unknown:
            return false
        }
        return await outstandingBlockingNativeToolCallNames().isEmpty
    }

    func listHooksForCurrentWorkspace() async throws -> CodexHookInventory {
        throw CodexHookTrustError.unsupportedMethod(method: "hooks/list")
    }

    func trustHooksForCurrentWorkspace(
        expectedCandidates _: [CodexHookTrustCandidate],
        expectedInventoryFingerprint _: String
    ) async throws -> CodexHookInventory {
        throw CodexHookTrustError.unsupportedMethod(method: "config/batchWrite")
    }

    func cleanupConversation(_ handle: ProviderConversationCleanupHandle, action: ProviderConversationCleanupAction) async -> ProviderConversationCleanupOutcome {
        .unsupported(message: "Codex runtime has no local API for \(action.rawValue) cleanup of conversations.")
    }
}

extension CodexNativeSessionController {
    typealias CommandExecutionRunningUpdate = CodexCommandExecutionRunningUpdate

    typealias ItemScope = CodexItemScope

    struct AssistantCompletionPayload: Equatable {
        let scope: ItemScope
        let text: String
    }

    struct TurnFailure: Equatable {
        let message: String
        let codexErrorInfo: String?
        let additionalDetails: String?

        init(
            message: String,
            codexErrorInfo: String? = nil,
            additionalDetails: String? = nil
        ) {
            self.message = message
            self.codexErrorInfo = codexErrorInfo
            self.additionalDetails = additionalDetails
        }
    }

    struct TurnScope: Hashable {
        let threadID: String
        let turnID: String
    }

    struct ReasoningDeltaPayload: Equatable {
        enum Kind: Equatable {
            case summary
            case text
        }

        let text: String
        let kind: Kind
        let itemID: String?
        let groupID: String?
        let index: Int?
        let scope: ItemScope?
    }

    struct ReasoningCompletionPayload: Equatable {
        let scope: ItemScope
        let summary: [String]
        let content: [String]
    }

    struct AssistantEmittedTextState {
        var itemID: String?
        var text: String
    }

    struct FileChangeStreamState {
        let itemID: String
        let invocationID: UUID?
        var argsJSON: String?
        var latestResultJSON: String?
        var accumulatedOutput: String
        var status: String
    }

    enum CommandExecutionEventFamily {
        case raw
        case normalized
    }

    struct CommandExecutionMirrorState {
        let family: CommandExecutionEventFamily
        var lastSeenAt: Date
        var completed = false
    }

    enum TurnStatus {
        case completed
        case interrupted
        case failed
    }

    struct ChatgptAuthTokensRefreshRequest: Equatable {
        enum Reason: Equatable {
            case unauthorized
        }

        let requestID: CodexAppServerRequestID
        let reason: Reason
        let previousAccountID: String?
    }

    struct ChatgptAuthTokensRefreshResponse: Equatable {
        let accessToken: String
        let chatgptAccountID: String
        let chatgptPlanType: String?

        var payload: [String: Any] {
            var result: [String: Any] = [
                "accessToken": accessToken,
                "chatgptAccountId": chatgptAccountID
            ]
            if let chatgptPlanType {
                result["chatgptPlanType"] = chatgptPlanType
            }
            return result
        }
    }

    struct ServerRequestIssue: Equatable {
        enum Kind: String, Equatable {
            case authTokensRefreshInvalidParams = "auth-tokens-refresh-invalid-params"
            case authTokensRefreshUnavailable = "auth-tokens-refresh-unavailable"
            case authTokensRefreshFailed = "auth-tokens-refresh-failed"
            case requestUserInputInvalidParams = "request-user-input-invalid-params"
            case mcpElicitationInvalidParams = "mcp-elicitation-invalid-params"
            case mcpElicitationUnsupported = "mcp-elicitation-unsupported"
            case permissionsRequestUnsupported = "permissions-request-unsupported"
            case dynamicToolCallUnsupported = "dynamic-tool-call-unsupported"
            case unsupportedMethod = "unsupported-method"
        }

        let requestID: CodexAppServerRequestID
        let method: String
        let kind: Kind
        let message: String
    }

    struct LivenessActivity: Equatable {
        enum Kind: String, Equatable {
            case threadStatusChanged = "thread-status-changed"
            case turnPlanUpdated = "turn-plan-updated"
            case turnDiffUpdated = "turn-diff-updated"
            case itemPlanDelta = "item-plan-delta"
            case mcpToolProgress = "mcp-tool-progress"
            case commandOrProcessOutput = "command-or-process-output"
            case processExited = "process-exited"
            case hookLifecycle = "hook-lifecycle"
            case protocolMetadata = "protocol-metadata"
            case warning
            case deprecationNotice = "deprecation-notice"
            case serverRequestResolved = "server-request-resolved"
        }

        let kind: Kind
        let method: String
        let threadID: String?
        let turnID: String?
        let itemID: String?
        let activeFlags: [String]
        let message: String?
    }

    struct ErrorNotification: Equatable {
        let message: String
        let willRetry: Bool?
        let threadID: String?
        let turnID: String?
        let itemID: String?
        /// Codex's underlying error text, e.g. the provider's capacity message on a retry notice.
        let additionalDetails: String?
        /// Codex's structured error classification, rendered as text (JSON for object payloads).
        let codexErrorInfo: String?

        init(
            message: String,
            willRetry: Bool?,
            threadID: String?,
            turnID: String?,
            itemID: String? = nil,
            additionalDetails: String? = nil,
            codexErrorInfo: String? = nil
        ) {
            self.message = message
            self.willRetry = willRetry
            self.threadID = threadID
            self.turnID = turnID
            self.itemID = itemID
            self.additionalDetails = additionalDetails
            self.codexErrorInfo = codexErrorInfo
        }
    }

    typealias ChatgptAuthTokensRefreshHandler = @Sendable (ChatgptAuthTokensRefreshRequest) async throws -> ChatgptAuthTokensRefreshResponse

    /// Original MCP item.id from the pinned native stream, alongside the local display UUID.
    typealias MCPToolIdentity = CodexMCPToolIdentity

    struct ResponseUsage: Equatable {
        let inputTokens: Int
        let outputTokens: Int
    }

    enum Event {
        case assistantDelta(String)
        case canonicalAssistantDelta(text: String, scope: ItemScope)
        case assistantCompleted(AssistantCompletionPayload)
        case reasoningDelta(ReasoningDeltaPayload)
        case reasoningCompleted(ReasoningCompletionPayload)
        case tokenUsage(AgentContextUsage)
        case responseUsage(threadID: String, turnID: String, responseID: String?, usage: ResponseUsage?)
        case turnStarted(turnID: String?)
        case turnCompleted(turnID: String?, status: TurnStatus, failure: TurnFailure? = nil)
        case contextCompactionStarted(turnID: String?)
        case contextCompacted(turnID: String?)
        case approvalRequest(AgentApprovalRequest)
        case permissionsRequest(AgentPermissionsRequest)
        case requestUserInput(AgentRequestUserInputRequest)
        case mcpElicitationRequest(AgentMCPElicitationRequest)
        case serverRequestIssue(ServerRequestIssue)
        case toolCall(name: String, invocationID: UUID?, argsJSON: String?, mcpIdentity: MCPToolIdentity? = nil)
        case toolResult(name: String, invocationID: UUID?, argsJSON: String?, resultJSON: String, isError: Bool?, mcpIdentity: MCPToolIdentity? = nil)
        case commandExecutionRunning(CommandExecutionRunningUpdate)
        case livenessActivity(LivenessActivity)
        case errorNotification(ErrorNotification)
        case error(String)
        case system(String)
    }

    struct SessionRef: Equatable {
        var conversationID: String
        var rolloutPath: String?
        var model: String?
        var reasoningEffort: String?
        /// How the thread's base instructions were chosen at start; nil when unknown.
        var instructionMode: CodexThreadInstructionMode?
    }

    enum ThreadGoalStatus: String, Equatable {
        case active
        case paused
        case blocked
        case usageLimited
        case budgetLimited
        case complete
    }

    struct ThreadGoal: Equatable {
        let threadID: String
        let objective: String
        let status: ThreadGoalStatus
        let tokenBudget: Int64?
        let tokensUsed: Int64
        let timeUsedSeconds: Int64
        let createdAt: Int64
        let updatedAt: Int64
    }

    struct ThreadSnapshot: Equatable {
        enum RuntimeStatus: Equatable {
            /// Codex sent no status, or one this version does not recognize.
            case unknown
            case notLoaded
            case idle
            case systemError
            case active(activeFlags: [String])

            var isActive: Bool {
                if case .active = self {
                    return true
                }
                return false
            }
        }

        struct ToolItemObservation: Equatable {
            enum Kind: Equatable {
                case commandExecution
                case mcpToolCall
                case dynamicToolCall
                case fileChange
            }

            enum Status: Equatable {
                case inProgress
                case terminal
                case unknown
            }

            let turnID: String
            let itemID: String
            let invocationID: UUID?
            let kind: Kind
            let toolName: String?
            let processID: String?
            let status: Status
        }

        let conversationID: String
        let rolloutPath: String?
        let model: String?
        let reasoningEffort: String?
        let runtimeStatus: RuntimeStatus
        let currentTurnID: String?
        let activeTurnIDs: [String]
        /// False when bounded metadata omits older turns; absence cannot prove uniqueness.
        /// Describes pagination coverage, not whether turn metadata or items were requested.
        let hasCompleteTurnMetadata: Bool
        /// Identifier paired with `latestTurnStatus`; this is the last terminal turn, not an active turn.
        let latestTerminalTurnID: String?
        let latestTurnStatus: TurnStatus?
        /// Terminal status of the newest turn itself. Unlike `latestTurnStatus`, this never falls
        /// back to an older turn: nil means the newest turn is running, unreadable or absent.
        let newestTurnStatus: TurnStatus?
        let latestTurnFailure: TurnFailure?
        let activeToolItems: [ToolItemObservation]
        let hasAuthoritativeActiveTurnItems: Bool

        init(
            conversationID: String,
            rolloutPath: String?,
            model: String?,
            reasoningEffort: String?,
            runtimeStatus: RuntimeStatus,
            currentTurnID: String?,
            activeTurnIDs: [String],
            hasCompleteTurnMetadata: Bool = true,
            latestTerminalTurnID: String? = nil,
            latestTurnStatus: TurnStatus?,
            newestTurnStatus: TurnStatus? = nil,
            latestTurnFailure: TurnFailure? = nil,
            activeToolItems: [ToolItemObservation] = [],
            hasAuthoritativeActiveTurnItems: Bool = false
        ) {
            self.conversationID = conversationID
            self.rolloutPath = rolloutPath
            self.model = model
            self.reasoningEffort = reasoningEffort
            self.runtimeStatus = runtimeStatus
            self.currentTurnID = currentTurnID
            self.activeTurnIDs = activeTurnIDs
            self.hasCompleteTurnMetadata = hasCompleteTurnMetadata
            self.latestTerminalTurnID = latestTerminalTurnID
            self.latestTurnStatus = latestTurnStatus
            self.newestTurnStatus = newestTurnStatus
            self.latestTurnFailure = latestTurnFailure
            self.activeToolItems = activeToolItems
            self.hasAuthoritativeActiveTurnItems = hasAuthoritativeActiveTurnItems
        }

        var sessionRef: SessionRef {
            SessionRef(
                conversationID: conversationID,
                rolloutPath: rolloutPath,
                model: model,
                reasoningEffort: reasoningEffort
            )
        }

        var activeFlags: [String] {
            if case let .active(activeFlags) = runtimeStatus {
                return activeFlags
            }
            return []
        }

        var hasActiveTurn: Bool {
            runtimeStatus.isActive || !activeTurnIDs.isEmpty
        }
    }

    struct Options {
        /// Timeout for setup/control-plane requests (initialize, thread/start, thread/resume).
        /// A finite timeout prevents indefinite hangs when the app-server becomes wedged.
        /// Does NOT apply to turn/start, which can block for extended model reasoning.
        var requestTimeout: TimeInterval?
        var exactResponseUsageEnabled = false
        var configOverridesProvider: @Sendable () async -> [String: Any]
        var approvalPolicyProvider: @Sendable () -> CodexAgentToolPreferences.ApprovalPolicy
        var sandboxModeProvider: @Sendable () -> CodexAgentToolPreferences.SandboxMode
        var approvalReviewerProvider: @Sendable () -> CodexAgentToolPreferences.ApprovalReviewer = { CodexAgentToolPreferences.approvalReviewer() }
        var userConfiguredPermissionReader: CodexAgentToolPreferences.SecurePermissionReader?
        var authTokensRefreshHandler: ChatgptAuthTokensRefreshHandler?
        /// Process-level reasoning summary override for app-server launch.
        /// Nil preserves Codex process defaults; non-nil values are explicit process overrides.
        /// Agent Mode omits this so thread start/resume config is authoritative.
        var processModelReasoningSummary: CodexOverrides.ReasoningSummary?
        var capabilities: CodexCapabilitySettings = .disabled
        var goalSupportEnabled = false
        var reasoningSummariesEnabled = false
        var memoriesEnabled: Bool?
        var computerUseEnabled = false
        var computerUseClientPathProvider: @Sendable () -> String? = { CodexNativeSessionController.computerUseClientPath() }
        var mcpServerEntriesProvider: @Sendable () -> [MCPIntegrationHelper.CodexServerEntry] = { MCPIntegrationHelper.codexMCPServerEntries() }
        var skillExtraRootsProvider: @Sendable () -> [URL] = { [] }

        /// Fail-closed RepoPrompt MCP provisioning validator, applied by `startOrResume` only for a
        /// child that expects RepoPrompt MCP tools; throwing aborts the start before any process
        /// launch or thread request. The runtime is resolved once from the app-server launch
        /// environment and passed through unchanged. Inject in tests; production uses the default below.
        var repoPromptMCPProvisioner: @Sendable (CodexRuntimeAuthority.Runtime) async throws -> Void = Options.ensureDefaultRepoPromptMCPProvisioning

        init(
            requestTimeout: TimeInterval? = nil,
            exactResponseUsageEnabled: Bool = false,
            configOverridesProvider: @escaping @Sendable () async -> [String: Any],
            approvalPolicyProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalPolicy,
            sandboxModeProvider: @escaping @Sendable () -> CodexAgentToolPreferences.SandboxMode,
            approvalReviewerProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalReviewer = { CodexAgentToolPreferences.approvalReviewer() },
            userConfiguredPermissionReader: CodexAgentToolPreferences.SecurePermissionReader? = nil,
            authTokensRefreshHandler: ChatgptAuthTokensRefreshHandler? = nil,
            processModelReasoningSummary: CodexOverrides.ReasoningSummary? = nil,
            capabilities: CodexCapabilitySettings = .disabled,
            goalSupportEnabled: Bool = false,
            reasoningSummariesEnabled: Bool = false,
            memoriesEnabled: Bool? = nil,
            computerUseEnabled: Bool = false,
            computerUseClientPathProvider: @escaping @Sendable () -> String? = { CodexNativeSessionController.computerUseClientPath() },
            mcpServerEntriesProvider: @escaping @Sendable () -> [MCPIntegrationHelper.CodexServerEntry] = { MCPIntegrationHelper.codexMCPServerEntries() },
            skillExtraRootsProvider: @escaping @Sendable () -> [URL] = { [] },
            repoPromptMCPProvisioner: @escaping @Sendable (CodexRuntimeAuthority.Runtime) async throws -> Void = Options.ensureDefaultRepoPromptMCPProvisioning
        ) {
            self.requestTimeout = requestTimeout
            self.exactResponseUsageEnabled = exactResponseUsageEnabled
            self.configOverridesProvider = configOverridesProvider
            self.approvalPolicyProvider = approvalPolicyProvider
            self.sandboxModeProvider = sandboxModeProvider
            self.approvalReviewerProvider = approvalReviewerProvider
            self.userConfiguredPermissionReader = userConfiguredPermissionReader
            self.authTokensRefreshHandler = authTokensRefreshHandler
            self.processModelReasoningSummary = processModelReasoningSummary
            self.capabilities = capabilities
            self.goalSupportEnabled = goalSupportEnabled
            self.reasoningSummariesEnabled = reasoningSummariesEnabled
            self.memoriesEnabled = memoriesEnabled
            self.computerUseEnabled = computerUseEnabled
            self.computerUseClientPathProvider = computerUseClientPathProvider
            self.mcpServerEntriesProvider = mcpServerEntriesProvider
            self.skillExtraRootsProvider = skillExtraRootsProvider
            self.repoPromptMCPProvisioner = repoPromptMCPProvisioner
        }

        /// Compatibility initializer evaluating legacy feature closures synchronously into values.
        init(
            requestTimeout: TimeInterval? = nil,
            exactResponseUsageEnabled: Bool = false,
            configOverridesProvider: @escaping @Sendable () async -> [String: Any],
            approvalPolicyProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalPolicy,
            sandboxModeProvider: @escaping @Sendable () -> CodexAgentToolPreferences.SandboxMode,
            approvalReviewerProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalReviewer = { CodexAgentToolPreferences.approvalReviewer() },
            userConfiguredPermissionReader: CodexAgentToolPreferences.SecurePermissionReader? = nil,
            authTokensRefreshHandler: ChatgptAuthTokensRefreshHandler? = nil,
            processModelReasoningSummary: CodexOverrides.ReasoningSummary? = nil,
            capabilitiesProvider: () -> CodexCapabilitySettings = { .disabled },
            goalSupportEnabledProvider: () -> Bool,
            reasoningSummariesEnabledProvider: () -> Bool,
            memoriesEnabledProvider: () -> Bool,
            computerUseEnabledProvider: () -> Bool,
            computerUseClientPathProvider: @escaping @Sendable () -> String? = { CodexNativeSessionController.computerUseClientPath() },
            mcpServerEntriesProvider: @escaping @Sendable () -> [MCPIntegrationHelper.CodexServerEntry] = { MCPIntegrationHelper.codexMCPServerEntries() },
            skillExtraRootsProvider: @escaping @Sendable () -> [URL] = { [] },
            repoPromptMCPProvisioner: @escaping @Sendable (CodexRuntimeAuthority.Runtime) async throws -> Void = Options.ensureDefaultRepoPromptMCPProvisioning
        ) {
            self.init(
                requestTimeout: requestTimeout,
                exactResponseUsageEnabled: exactResponseUsageEnabled,
                configOverridesProvider: configOverridesProvider,
                approvalPolicyProvider: approvalPolicyProvider,
                sandboxModeProvider: sandboxModeProvider,
                approvalReviewerProvider: approvalReviewerProvider,
                userConfiguredPermissionReader: userConfiguredPermissionReader,
                authTokensRefreshHandler: authTokensRefreshHandler,
                processModelReasoningSummary: processModelReasoningSummary,
                capabilities: capabilitiesProvider(),
                goalSupportEnabled: goalSupportEnabledProvider(),
                reasoningSummariesEnabled: reasoningSummariesEnabledProvider(),
                memoriesEnabled: memoriesEnabledProvider(),
                computerUseEnabled: computerUseEnabledProvider(),
                computerUseClientPathProvider: computerUseClientPathProvider,
                mcpServerEntriesProvider: mcpServerEntriesProvider,
                skillExtraRootsProvider: skillExtraRootsProvider,
                repoPromptMCPProvisioner: repoPromptMCPProvisioner
            )
        }

        /// Fails closed only on a real `ensureServerForDiscovery(runtime:)` directory-create/config-write
        /// failure — an existing entry needing no change reports success, so a healthy no-op is not misread.
        private static func ensureDefaultRepoPromptMCPProvisioning(
            runtime: CodexRuntimeAuthority.Runtime
        ) async throws {
            let result = CodexIntegrationConfiguration.ensureServerForDiscovery(runtime: runtime)
            guard result.success else {
                throw AIProviderError.invalidConfiguration(
                    detail: result.errorMessage ?? MCPBootstrapReadinessError.provisioningUnavailable.localizedDescription
                )
            }
        }

        static func agentModeDefault(
            approvalPolicyProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalPolicy = { CodexAgentToolPreferences.approvalPolicy() },
            sandboxModeProvider: @escaping @Sendable () -> CodexAgentToolPreferences.SandboxMode = { CodexAgentToolPreferences.sandboxMode() },
            approvalReviewerProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalReviewer = { CodexAgentToolPreferences.approvalReviewer() },
            shellToolEnabled: Bool? = nil,
            suppressThirdPartyMCPServers: Bool = false,
            capabilities: CodexCapabilitySettings = .disabled,
            goalSupportEnabled: Bool = false,
            reasoningSummariesEnabled: Bool = false,
            memoriesEnabled: Bool = false,
            computerUseEnabled: Bool = false,
            computerUseClientPathProvider: @escaping @Sendable () -> String? = { CodexNativeSessionController.computerUseClientPath() },
            mcpServerEntriesProvider: @escaping @Sendable () -> [MCPIntegrationHelper.CodexServerEntry] = { MCPIntegrationHelper.codexMCPServerEntries() },
            contextWindowSelection: CodexContextWindowPreferences.Selection = .codexDefault,
            permissionReader: CodexAgentToolPreferences.SecurePermissionReader = .init(),
            readsUserConfiguredRequestPermissions: Bool = false
        ) -> Options {
            let appsEnabled = capabilities.appsEnabled
            let pluginsEnabled = capabilities.pluginsEnabled
            let mcpElicitationEnabled = capabilities.mcpElicitationEnabled
            let toolSuggestionsEnabled = capabilities.toolSuggestionsEnabled
            let contextWindowRaw = contextWindowSelection.rawValue
            return Options(
                requestTimeout: 120,
                configOverridesProvider: {
                    let entries = mcpServerEntriesProvider()
                    let permissions = await permissionReader.snapshot(for: entries)
                    let resolvedCapabilities = CodexCapabilitySettings(
                        appsEnabled: appsEnabled,
                        pluginsEnabled: pluginsEnabled,
                        mcpElicitationEnabled: mcpElicitationEnabled,
                        toolSuggestionsEnabled: toolSuggestionsEnabled
                    )
                    return CodexNativeSessionController.defaultAppServerConfigOverrides(
                        shellToolEnabled: shellToolEnabled,
                        suppressThirdPartyMCPServers: suppressThirdPartyMCPServers,
                        capabilities: resolvedCapabilities,
                        goalSupportEnabled: goalSupportEnabled,
                        reasoningSummariesEnabled: reasoningSummariesEnabled,
                        memoriesEnabled: memoriesEnabled,
                        computerUseEnabled: computerUseEnabled,
                        computerUseClientPath: computerUseClientPathProvider(),
                        serverEntries: entries,
                        contextWindowSelection: CodexContextWindowPreferences.selection(raw: contextWindowRaw),
                        permissionSnapshot: permissions
                    )
                },
                approvalPolicyProvider: approvalPolicyProvider,
                sandboxModeProvider: sandboxModeProvider,
                approvalReviewerProvider: approvalReviewerProvider,
                userConfiguredPermissionReader: readsUserConfiguredRequestPermissions ? permissionReader : nil,
                authTokensRefreshHandler: nil,
                processModelReasoningSummary: nil,
                capabilities: capabilities,
                goalSupportEnabled: goalSupportEnabled,
                reasoningSummariesEnabled: reasoningSummariesEnabled,
                memoriesEnabled: memoriesEnabled,
                computerUseEnabled: computerUseEnabled,
                computerUseClientPathProvider: computerUseClientPathProvider,
                mcpServerEntriesProvider: mcpServerEntriesProvider,
                skillExtraRootsProvider: {
                    [AgentSupportDirectoryCatalog.globalRootURLs().agentsSkills]
                }
            )
        }

        /// Compatibility factory for callers that still supply actor-isolated feature closures;
        /// evaluates them once up front into values so controller work never hops back to main.
        @MainActor
        static func agentModeDefault(
            approvalPolicyProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalPolicy = { CodexAgentToolPreferences.approvalPolicy() },
            sandboxModeProvider: @escaping @Sendable () -> CodexAgentToolPreferences.SandboxMode = { CodexAgentToolPreferences.sandboxMode() },
            approvalReviewerProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalReviewer = { CodexAgentToolPreferences.approvalReviewer() },
            shellToolEnabled: Bool? = nil,
            suppressThirdPartyMCPServers: Bool = false,
            capabilitiesProvider: @MainActor () -> CodexCapabilitySettings,
            goalSupportEnabledProvider: @MainActor () -> Bool,
            reasoningSummariesEnabledProvider: @MainActor () -> Bool,
            memoriesEnabledProvider: @MainActor () -> Bool,
            computerUseEnabledProvider: @MainActor () -> Bool,
            computerUseClientPathProvider: @escaping @Sendable () -> String? = { CodexNativeSessionController.computerUseClientPath() },
            mcpServerEntriesProvider: @escaping @Sendable () -> [MCPIntegrationHelper.CodexServerEntry] = { MCPIntegrationHelper.codexMCPServerEntries() },
            contextWindowSelection: CodexContextWindowPreferences.Selection = .codexDefault,
            permissionReader: CodexAgentToolPreferences.SecurePermissionReader = .init(),
            readsUserConfiguredRequestPermissions: Bool = false
        ) -> Options {
            agentModeDefault(
                approvalPolicyProvider: approvalPolicyProvider,
                sandboxModeProvider: sandboxModeProvider,
                approvalReviewerProvider: approvalReviewerProvider,
                shellToolEnabled: shellToolEnabled,
                suppressThirdPartyMCPServers: suppressThirdPartyMCPServers,
                capabilities: capabilitiesProvider(),
                goalSupportEnabled: goalSupportEnabledProvider(),
                reasoningSummariesEnabled: reasoningSummariesEnabledProvider(),
                memoriesEnabled: memoriesEnabledProvider(),
                computerUseEnabled: computerUseEnabledProvider(),
                computerUseClientPathProvider: computerUseClientPathProvider,
                mcpServerEntriesProvider: mcpServerEntriesProvider,
                contextWindowSelection: contextWindowSelection,
                permissionReader: permissionReader,
                readsUserConfiguredRequestPermissions: readsUserConfiguredRequestPermissions
            )
        }
    }

    enum ClientShutdownBehavior {
        case none
        case stopOnShutdown
    }

    struct HookTrustFaultInjection {
        let settlementRecoveryExecutor: (@Sendable () async throws -> Void)?
        let mutationExecutor: CodexHookTrustMutationExecutor?
        let threadRebindCommitPreparation: (@Sendable () async -> Void)?

        init(
            settlementRecoveryExecutor: (@Sendable () async throws -> Void)? = nil,
            mutationExecutor: CodexHookTrustMutationExecutor? = nil,
            threadRebindCommitPreparation: (@Sendable () async -> Void)? = nil
        ) {
            self.settlementRecoveryExecutor = settlementRecoveryExecutor
            self.mutationExecutor = mutationExecutor
            self.threadRebindCommitPreparation = threadRebindCommitPreparation
        }
    }

    enum ThreadMemoryMode: String {
        case enabled
        case disabled
    }

    enum LifecycleState {
        case fresh
        case binding
        case active
        case shuttingDown
        case terminated
    }

    enum BufferedInbound {
        case notification(CodexAppServerClient.Notification)
        case serverRequest(CodexAppServerClient.ServerRequest)
    }

    enum InboundStreamKind {
        case notifications
        case serverRequests

        var sourceDescription: String {
            switch self {
            case .notifications: "notifications"
            case .serverRequests: "serverRequests"
            }
        }
    }

    struct LifecycleAuthorityReconciliationLineage: Equatable {
        let expectedCurrentTurnID: String
        let acceptedDispatchTurnID: String
    }

    enum LifecycleAuthorityObservationKind: Equatable {
        case started
        case completed
    }

    struct LifecycleAuthorityObservation: Equatable {
        let lineage: LifecycleAuthorityReconciliationLineage
        let kind: LifecycleAuthorityObservationKind
    }

    struct ThreadBindingContext {
        let existing: SessionRef?
        let baseInstructions: String
        let developerInstructions: String?
        let instructionMode: CodexThreadInstructionMode?
        let model: String?
        let reasoningEffort: String?
        let serviceTier: String?
    }
}

extension CodexNativeSessionController: CodexSessionControlling {}

enum CommandExecutionOutputSanitizer {
    private static let escapeChar = "\u{001B}"
    private static let csiRegex = try! NSRegularExpression(
        pattern: #"(?:\x1B\[|\x9B)[0-?]*[ -/]*[@-~]"#,
        options: []
    )
    private static let oscRegex = try! NSRegularExpression(
        pattern: #"\x1B\][\s\S]*?(?:\x07|\x1B\\)"#,
        options: []
    )
    private static let dcsRegex = try! NSRegularExpression(
        pattern: #"\x1B[P^_X][\s\S]*?\x1B\\"#,
        options: []
    )
    private static let singleEscapeRegex = try! NSRegularExpression(
        pattern: #"\x1B[@-Z\\-_]"#,
        options: []
    )

    static func sanitize(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        guard requiresSanitization(raw) else { return raw }
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        text = stripEscapeSequences(text)
        text = applyBackspaces(text)
        text = applyCarriageReturnOverwrite(text)
        text = stripUnwantedControlScalars(text)
        return text
    }

    private static func stripEscapeSequences(_ input: String) -> String {
        guard input.contains(escapeChar) || input.contains("\u{009B}") else { return input }
        let fullRange = NSRange(input.startIndex ..< input.endIndex, in: input)
        var output = csiRegex.stringByReplacingMatches(in: input, options: [], range: fullRange, withTemplate: "")
        let rangeAfterCSI = NSRange(output.startIndex ..< output.endIndex, in: output)
        output = oscRegex.stringByReplacingMatches(in: output, options: [], range: rangeAfterCSI, withTemplate: "")
        let rangeAfterOSC = NSRange(output.startIndex ..< output.endIndex, in: output)
        output = dcsRegex.stringByReplacingMatches(in: output, options: [], range: rangeAfterOSC, withTemplate: "")
        let rangeAfterDCS = NSRange(output.startIndex ..< output.endIndex, in: output)
        output = singleEscapeRegex.stringByReplacingMatches(in: output, options: [], range: rangeAfterDCS, withTemplate: "")
        return output
    }

    private static func requiresSanitization(_ input: String) -> Bool {
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x1B, 0x9B, 0x08, 0x0D:
                return true
            case 0x00 ... 0x1F where scalar.value != 0x09 && scalar.value != 0x0A:
                return true
            default:
                continue
            }
        }
        return false
    }

    private static func applyBackspaces(_ input: String) -> String {
        guard input.contains("\u{0008}") else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        for scalar in input.unicodeScalars {
            if scalar.value == 0x08 {
                if !output.isEmpty {
                    output.removeLast()
                }
                continue
            }
            output.unicodeScalars.append(scalar)
        }
        return output
    }

    private static func applyCarriageReturnOverwrite(_ input: String) -> String {
        guard input.contains("\r") else { return input }
        let lines = input.split(separator: "\n", omittingEmptySubsequences: false)
        let rewritten = lines.map { line -> String in
            guard let segment = line.split(separator: "\r", omittingEmptySubsequences: false).last else { return "" }
            return String(segment)
        }
        return rewritten.joined(separator: "\n")
    }

    private static func stripUnwantedControlScalars(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x09, 0x0A:
                output.unicodeScalars.append(scalar)
            case 0x20 ... 0x10FFFF:
                output.unicodeScalars.append(scalar)
            default:
                continue
            }
        }
        return output
    }
}

enum CodexSessionControllerError: LocalizedError {
    case attachmentsUnsupported
    case emptyUserTurn
    case invalidResumeReferenceMissingThreadID
    case invalidLifecycleState(String)

    var errorDescription: String? {
        switch self {
        case .attachmentsUnsupported:
            "This Codex session controller does not support image attachments."
        case .emptyUserTurn:
            "Cannot send an empty user turn."
        case .invalidResumeReferenceMissingThreadID:
            "Cannot resume this Codex thread because its saved thread ID is missing. Start a new Codex thread instead."
        case let .invalidLifecycleState(description):
            "This Codex session controller cannot be started because it is \(description). Create a new controller instance."
        }
    }
}

extension CodexSessionControlling {
    func acknowledgePendingTurnFailure(
        turnID _: String?,
        failure _: CodexNativeSessionController.TurnFailure
    ) async {}

    func pendingTurnFailure(
        turnID _: String?
    ) async -> CodexNativeSessionController.TurnFailure? {
        nil
    }

    func prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
        expectedCurrentTurnID _: String,
        acceptedDispatchTurnID _: String
    ) async -> Bool {
        true
    }

    func readThreadSnapshot(
        includeTurns _: Bool,
        timeout _: TimeInterval?
    ) async throws -> CodexNativeSessionController.ThreadSnapshot {
        assertionFailure("\(type(of: self)) must implement readThreadSnapshot(includeTurns:timeout:)")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func readNativeToolProbeSnapshot(
        expectedTurnID _: String,
        timeout: TimeInterval?
    ) async throws -> CodexNativeSessionController.ThreadSnapshot {
        try await readThreadSnapshot(includeTurns: true, timeout: timeout)
    }

    func setThreadName(_: String, threadID _: String?) async throws {}

    func reconcileAndInterruptCurrentTurn() async throws -> CodexTurnInterruptReceipt {
        await cancelCurrentTurn()
        return CodexTurnInterruptReceipt(interruptedTurnID: "<legacy-cancel>")
    }

    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        try await startOrResume(existing: existing, baseInstructions: baseInstructions)
    }

    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier _: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        try await startOrResume(
            existing: existing,
            baseInstructions: baseInstructions,
            model: model,
            reasoningEffort: reasoningEffort
        )
    }

    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        developerInstructions _: String?,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        try await startOrResume(
            existing: existing,
            baseInstructions: baseInstructions,
            model: model,
            reasoningEffort: reasoningEffort,
            serviceTier: serviceTier
        )
    }

    func compactThread() async throws {
        assertionFailure("\(type(of: self)) must implement compactThread()")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func getThreadGoal() async throws -> CodexNativeSessionController.ThreadGoal? {
        assertionFailure("\(type(of: self)) must implement getThreadGoal()")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func setThreadGoalObjective(_: String) async throws -> CodexNativeSessionController.ThreadGoal {
        assertionFailure("\(type(of: self)) must implement setThreadGoalObjective(_:)")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func setThreadGoalStatus(_: CodexNativeSessionController.ThreadGoalStatus) async throws -> CodexNativeSessionController.ThreadGoal {
        assertionFailure("\(type(of: self)) must implement setThreadGoalStatus(_:)")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func clearThreadGoal() async throws -> Bool {
        assertionFailure("\(type(of: self)) must implement clearThreadGoal()")
        throw CodexAppServerClient.ClientError.invalidResponse
    }
}
