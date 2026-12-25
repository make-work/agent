import Combine
import Foundation
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptSettingsCore
import RepoPromptShared

// MARK: - Runtime-side Pending Interaction Descriptor Builder

extension AgentPendingInteractionDescriptor {
    /// Builds the descriptor for the interaction whose card is currently shown for `session`.
    ///
    /// Lives in `Features/AgentMode/Runtime/` so it moves onto `@AgentSessionActor` alongside
    /// `AgentTabSession` at the W4 switch without forcing `Models/` onto the session actor.
    @AgentSessionActor
    static func make(from session: AgentTabSession) -> AgentPendingInteractionDescriptor? {
        if let request = session.pendingCodexHookReview {
            return AgentPendingInteractionDescriptor(
                id: request.id,
                kind: .hookReview,
                title: "Project Hook Approval",
                detail: "Codex is waiting for project-hook trust in \(request.executionCWD)."
            )
        }
        if let review = session.pendingApplyEditsReview {
            return AgentPendingInteractionDescriptor(
                id: review.id,
                kind: .applyEditsReview,
                title: "Review Edit",
                detail: review.path
            )
        }
        if let review = session.pendingWorktreeMergeReview {
            return AgentPendingInteractionDescriptor(
                id: review.id,
                kind: .worktreeMergeReview,
                title: "Worktree Merge Review",
                detail: "Merge \(review.sourceLabel) into \(review.targetLabel)."
            )
        }
        if let approval = session.pendingApproval {
            // The command is kept byte-exact (no trimming): it is what an Approve would authorize.
            let command = approval.command.flatMap { $0.isEmpty ? nil : $0 }
            let toolName = approval.details.first(where: { $0.label == "Tool" })?.value
            return AgentPendingInteractionDescriptor(
                id: approval.id,
                kind: .approval,
                title: approval.title,
                detail: command ?? w25NonEmpty(approval.reason) ?? w25NonEmpty(approval.grantRoot),
                approvalKind: approval.kind,
                supportsPlainApprove: approval.supportsPlainApprove,
                supportsDecline: approval.allows(.decline),
                command: command,
                toolName: toolName
            )
        }
        if let request = session.pendingPermissionsRequest {
            return AgentPendingInteractionDescriptor(
                id: request.id,
                kind: .permissions,
                title: request.title,
                detail: w25NonEmpty(request.reason) ?? "Requested additional permissions in \(request.cwd)."
            )
        }
        if let request = session.pendingMCPElicitationRequest {
            return AgentPendingInteractionDescriptor(
                id: request.id,
                kind: .mcpElicitation,
                title: request.title,
                detail: w25NonEmpty(request.prompt) ?? w25NonEmpty(request.message)
            )
        }
        if let request = session.pendingUserInputRequest {
            let single = request.questions.count == 1 ? request.questions.first : nil
            return AgentPendingInteractionDescriptor(
                id: request.id,
                kind: .userInput,
                title: w25NonEmpty(single?.header) ?? "Input Requested",
                detail: single.map(\.question) ?? "Provide the requested input (\(request.questions.count) questions).",
                questionID: single?.id,
                questionCount: request.questions.count,
                optionLabels: single?.options.map(\.label) ?? [],
                allowsMultiple: false,
                allowsCustom: single.map { $0.options.isEmpty || $0.isOtherOptionEnabled } ?? false,
                isSecret: request.questions.contains(where: \.isSecret)
            )
        }
        if let pending = session.pendingAskUser {
            let interaction = pending.interaction
            let single = interaction.questions.count == 1 ? interaction.questions.first : nil
            return AgentPendingInteractionDescriptor(
                id: interaction.id,
                kind: .askUser,
                title: w25NonEmpty(interaction.title) ?? w25NonEmpty(single?.header) ?? "Question",
                detail: single.map(\.question) ?? "Answer \(interaction.questions.count) questions.",
                questionID: single?.id,
                questionCount: interaction.questions.count,
                optionLabels: single?.optionLabels ?? [],
                allowsMultiple: single?.allowsMultiple ?? true,
                allowsCustom: single?.allowsCustom ?? false
            )
        }
        if session.runState == .waitingForUser,
           session.instructionContinuation != nil,
           let waitID = session.instructionWaitID
        {
            return AgentPendingInteractionDescriptor(
                id: waitID,
                kind: .instruction,
                title: "Waiting for Your Instruction",
                detail: w25NonEmpty(session.waitingPrompt) ?? defaultInstructionPrompt,
                allowsCustom: true
            )
        }
        return nil
    }

    private static func w25NonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

// MARK: - Pure Nonisolated Session Admin & Guard Value Helpers

/// Pure value formatting and parsing helpers used by session-actor runtime/services so they never
/// hop to the main actor just to build MCP error payloads or parse JSON arguments.
enum W25SessionAdminValues {
    static let inventoryGuidance = "Use covering grants directly. If authority is missing for cleanup or organizing, request observe together with needed mutation capabilities, then use inventory to select targets. A workspace scope covers only that workspace; history is not a scope inventory."

    static func denialError(reference: String) -> MCPError {
        MCPError.invalidParams("Session '\(reference)' is not available to this caller's scope. For a directly linked lane, use agent_session_link poll/wait/read, or steer/respond/stop with its Manage capability. For scope administration, call session_admin scope_status to inspect grants and operation requirements; request_scope asks the user for missing capabilities. If oversight tools are absent, call become_overseer and retry next turn from the original requesting session.")
    }

    static func denialError(sessionID: UUID) -> MCPError {
        denialError(reference: sessionID.uuidString)
    }

    static func notImplemented(_ op: String) -> MCPError {
        MCPError.invalidParams("not_implemented: session_admin '\(op)' is not implemented yet in this build.")
    }

    static func deniedValue(_ denial: DomainDelegationScopeDenial, sessionID: UUID?) throws -> Value {
        guard let code = denial.publicCode else {
            if let sessionID { throw denialError(sessionID: sessionID) }
            let (code, detail, retryable) = switch denial {
            case .selfTarget:
                ("self_target", "This operation cannot target your own session.", false)
            case .generationStale:
                ("scope_changed", "Your scope changed while this call ran. Call scope_status, then retry.", true)
            case .operationNotScopeAuthorizable:
                ("operation_not_scope_authorizable", "No delegation scope can authorize this operation; it stays with the user.", false)
            default:
                ("not_authorized", "No current grant of yours covers this operation on its targets. If you hold no scope, call session_admin request_scope with the capabilities the operation needs; otherwise call scope_status for your grants and the operation catalog, and inventory to check the targets are in scope.", false)
            }
            return .object([
                "result": .string("denied"), "code": .string(code), "subreason": .string(code),
                "detail": .string(detail), "retryable": .bool(retryable),
                "next_call": .object(["tool": .string("session_admin"), "arguments": .object(["op": .string("scope_status")])])
            ])
        }
        var value: [String: Value] = ["result": .string("denied"), "code": .string(code)]
        switch denial {
        case .mutationOwnerUnavailable:
            value["subreason"] = .string("replicated_binding")
            value["detail"] = .string("Your scope covers this session, but the app could not prove one current writer for the state this operation changes. Session loading or handoff must finish, or competing writable copies must be resolved, before retrying. Opening the target tab is not required when it already has one current writer.")
            value["retryable"] = .bool(false)
            value["recovery"] = .string("manual")
        case let .capabilityMissing(capability):
            value["capability"] = .string(capability.rawValue)
            value["detail"] = .string("This scope lacks \(capability.rawValue). Request a new scope including \(capability.rawValue) by calling session_admin request_scope with all capabilities needed by the operation; wait for the user's approval. Call session_admin scope_status for the operation catalog and your current grants. \(inventoryGuidance)")
        case let .guardrailExceeded(guardrail, limit, current):
            value["guardrail"] = .string(guardrail.rawValue)
            value["limit"] = .int(limit)
            value["current"] = .int(current)
        case let .confirmationRequired(reason):
            value["reason"] = .string(reason.rawValue)
            value["detail"] = .string("Retry with an idempotency_key to raise one confirmation card for the user.")
        default:
            break
        }
        if let sessionID { value["session_id"] = .string(sessionID.uuidString) }
        return .object(value)
    }

    static func scopeValue(_ record: DomainDelegationScopeRecord, now: Date, ending: OverseerScopeEnding? = nil) -> Value {
        let expired = record.isActive && record.grant.guardrails.isExpired(at: now)
        var value: [String: Value] = [
            "scope_id": .string(record.id.uuidString),
            "state": .string(expired ? DomainDelegationScopeState.expired.rawValue : record.state.rawValue),
            "kind": .string(record.grant.kind.label),
            "unrestricted": .bool(record.grant.unrestricted),
            "capabilities": capabilitiesValue(record.grant.capabilities),
            "guardrails": record.grant.unrestricted ? .object([:]) : guardrailsValue(record.grant.guardrails)
        ]
        if let ending {
            var evidence: [String: Value] = ["reason": .string(ending.reason.rawValue)]
            if let at = ending.at { evidence["at"] = .string(ISO8601DateFormatter().string(from: at)) }
            if let actor = ending.actorSessionID, actor == record.grant.granteeSessionID { evidence["actor_session_id"] = .string(actor.uuidString) }
            if let origin = ending.originatingScopeID { evidence["originating_scope_id"] = .string(origin.uuidString) }
            if let session = ending.originatingSessionID, session == record.grant.granteeSessionID { evidence["originating_session_id"] = .string(session.uuidString) }
            evidence["initiator"] = .string(ending.initiator)
            if let origin = ending.deletionOrigin { evidence["deletion_origin"] = .string(origin.rawValue) }
            if let removed = ending.fileRemoved { evidence["file_removed"] = .bool(removed) }
            value["ending"] = .object(evidence)
        }
        switch record.grant.kind {
        case let .session(target):
            value["target_session_id"] = .string(target.uuidString)
        case let .tree(rootSessionID):
            value["root_session_id"] = .string(rootSessionID.uuidString)
        case let .workspace(workspaceID):
            value["workspace_id"] = .string(workspaceID.uuidString)
        case .allSessions:
            break
        }
        if let parent = record.grant.parentScopeID {
            value["parent_scope_id"] = .string(parent.uuidString)
        }
        return .object(value)
    }

    static func parseCapabilities(
        _ value: Value?,
        kind: DomainDelegationScopeKind
    ) throws -> Set<DomainDelegationScopeCapability> {
        guard let value else {
            if case .session = kind { return [.observe, .control, .restructure] }
            if case .allSessions = kind { return DomainDelegationScopeCapability.organizeEverythingPreset }
            return DomainDelegationScopeCapability.manageTreePreset
        }
        guard let array = value.arrayValue, !array.isEmpty else {
            throw MCPError.invalidParams("session_admin capabilities must be a non-empty array.")
        }
        var result: Set<DomainDelegationScopeCapability> = []
        for element in array {
            guard let text = element.stringValue, let capability = DomainDelegationScopeCapability(rawValue: text) else {
                throw MCPError.invalidParams("session_admin capabilities contains an unknown capability.")
            }
            result.insert(capability)
        }
        return result
    }

    static func parseGuardrails(_ value: Value?) throws -> (DomainDelegationScopeGuardrails, Int?) {
        guard let value else { return (DomainDelegationScopeGuardrails(), nil) }
        guard let object = value.objectValue else {
            throw MCPError.invalidParams("session_admin guardrails must be an object.")
        }
        let known: Set = [
            "max_live_sessions", "max_depth", "max_worktrees", "expires_in_seconds", "bulk_confirmation_threshold"
        ]
        for key in object.keys.sorted() where !known.contains(key) {
            throw MCPError.invalidParams("session_admin guardrails does not support '\(key)'.")
        }
        func integer(_ key: String, minimum: Int) throws -> Int? {
            guard let raw = object[key] else { return nil }
            guard let number = raw.intValue, number >= minimum else {
                throw MCPError.invalidParams("session_admin guardrails.\(key) must be an integer >= \(minimum).")
            }
            return number
        }
        let guardrails = try DomainDelegationScopeGuardrails(
            maxLiveSessions: integer("max_live_sessions", minimum: 0),
            maxDepth: integer("max_depth", minimum: 0),
            maxWorktrees: integer("max_worktrees", minimum: 0),
            bulkConfirmationThreshold: integer("bulk_confirmation_threshold", minimum: 1)
                ?? DomainDelegationScopeGuardrails.defaultBulkConfirmationThreshold
        )
        let expiresInSeconds = try integer("expires_in_seconds", minimum: DelegationScopeRuntime.minimumExpirySeconds)
        if let expiresInSeconds, expiresInSeconds > DelegationScopeRuntime.maximumExpirySeconds {
            throw MCPError.invalidParams(
                "session_admin guardrails.expires_in_seconds must be at most \(DelegationScopeRuntime.maximumExpirySeconds)."
            )
        }
        return (guardrails, expiresInSeconds)
    }

    private static func capabilitiesValue(_ capabilities: Set<DomainDelegationScopeCapability>) -> Value {
        .array(DomainDelegationScopeCapability.allCases.filter(capabilities.contains).map { .string($0.rawValue) })
    }

    private static func guardrailsValue(_ guardrails: DomainDelegationScopeGuardrails) -> Value {
        var value: [String: Value] = [
            "bulk_confirmation_threshold": .int(guardrails.bulkConfirmationThreshold)
        ]
        if let limit = guardrails.maxLiveSessions { value["max_live_sessions"] = .int(limit) }
        if let limit = guardrails.maxDepth { value["max_depth"] = .int(limit) }
        if let limit = guardrails.maxWorktrees { value["max_worktrees"] = .int(limit) }
        if let expiresAt = guardrails.expiresAt {
            value["expires_at"] = .string(ISO8601DateFormatter().string(from: expiresAt))
        }
        return .object(value)
    }
}

// MARK: - Lock-Backed Workflow & Tool Availability Helpers

/// Off-main-safe workflow and tool availability queries backed by `ToolAvailability.disabledTools()`,
/// `GlobalSettingsStore.sharedOptionalFeatures()`, and `ServerNetworkManager.shared.toolsGloballyEnabled`.
enum W25WorkflowAvailability {
    static func housekeeping(
        routeToolSupport: MCPRouteToolSupport,
        enabled: Bool
    ) async -> RepoPromptWorkflowPrompts.Housekeeping {
        let disabledTools = await ToolAvailability.disabledTools()
        return AgentWorkflowAvailability.housekeeping(
            routeToolSupport: routeToolSupport,
            disabledToolNames: disabledTools,
            enabled: enabled && ServerNetworkManager.shared.toolsGloballyEnabled
        )
    }

    static func housekeeping(
        routeToolSupport: MCPRouteToolSupport,
        disabledToolNames: Set<String>,
        enabled: Bool
    ) -> RepoPromptWorkflowPrompts.Housekeeping {
        AgentWorkflowAvailability.housekeeping(
            routeToolSupport: routeToolSupport,
            disabledToolNames: disabledToolNames,
            enabled: enabled && ServerNetworkManager.shared.toolsGloballyEnabled
        )
    }

    static func current(
        _ workflow: AgentWorkflowDefinition?,
        routeToolSupport: MCPRouteToolSupport = MCPIndependentHostCapabilities.independentRouteToolSupport,
        sessionPolicy: AgentWorkflowAvailability.SessionPolicy = .init()
    ) async -> AgentWorkflowAvailability {
        let disabledTools = await ToolAvailability.disabledTools()
        return AgentWorkflowAvailability.evaluate(
            workflow?.builtInWorkflow,
            routeToolSupport: routeToolSupport,
            sessionPolicy: sessionPolicy,
            disabledToolNames: disabledTools,
            features: GlobalSettingsStore.sharedOptionalFeatures(),
            isMCPEnabled: ServerNetworkManager.shared.toolsGloballyEnabled
        )
    }

    static func currentSync(
        _ workflow: AgentWorkflowDefinition?,
        routeToolSupport: MCPRouteToolSupport = MCPIndependentHostCapabilities.independentRouteToolSupport,
        sessionPolicy: AgentWorkflowAvailability.SessionPolicy = .init()
    ) -> AgentWorkflowAvailability {
        AgentWorkflowAvailability.evaluate(
            workflow?.builtInWorkflow,
            routeToolSupport: routeToolSupport,
            sessionPolicy: sessionPolicy,
            disabledToolNames: persistedDisabledToolNames(),
            features: GlobalSettingsStore.sharedOptionalFeatures(),
            isMCPEnabled: ServerNetworkManager.shared.toolsGloballyEnabled
        )
    }

    /// Synchronous lock-backed / defaults-backed disabled tool names matching `ToolAvailabilityStore.shared`.
    static func persistedDisabledToolNames(defaults: UserDefaults = .standard) -> Set<String> {
        if defaults === UserDefaults.standard {
            return ToolAvailability.disabledToolsSnapshot()
        }
        let saved = Set(defaults.stringArray(forKey: "mcp.disabledTools") ?? [])
        let normalized = Set(saved.map { $0 == "agent_self" ? "self_compact" : $0 })
        return normalized.union(GlobalSettingsStore.sharedOptionalFeatures().suppressedToolNames)
    }

    static func isToolEnabledSync(_ name: String, defaults: UserDefaults = .standard) -> Bool {
        !persistedDisabledToolNames(defaults: defaults).contains(name)
    }
}

// MARK: - Main-Actor Combine Subscription Retention

/// Retains `@MainActor`-created Combine subscriptions behind a `Sendable` `UUID` handle so
/// `MainActor.run` never needs to return non-`Sendable` `AnyCancellable` or `AnyPublisher` values.
enum W25MainActorCancellables {
    private static let storage = OSAllocatedUnfairLock(uncheckedState: [UUID: AnyCancellable]())

    static func retain(_ cancellable: AnyCancellable) -> UUID {
        let id = UUID()
        storage.withLock { $0[id] = cancellable }
        return id
    }

    static func cancel(_ id: UUID) {
        let removed = storage.withLock { $0.removeValue(forKey: id) }
        removed?.cancel()
    }
}

// MARK: - Nonisolated Workspace Lease Path Helpers

/// Computes workspace paths and execution directories directly from `Lease`'s `nonisolated let`
/// `fileAccess` and `snapshot` properties without hopping to `@MainActor`.
enum W25LeaseHelpers {
    static func projectPaths(of lease: AgentHostWorkspaceResources.Lease) -> [String] {
        lease.fileAccess.permitsWorkspaceFiles ? lease.snapshot.document.metadata.canonicalLoadableRepoPaths : []
    }

    static func executionDirectory(
        of lease: AgentHostWorkspaceResources.Lease,
        for bindings: [AgentSessionWorktreeBinding]
    ) throws -> String? {
        guard lease.fileAccess.permitsWorkspaceFiles || bindings.isEmpty else {
            throw AgentHostWorkspaceResources.Failure.workspaceFilesUnavailable
        }
        return lease.fileAccess.workingDirectory(primaryWorkspacePath: projectPaths(of: lease).first)
    }
}

// MARK: - Lock-Backed Codex Controller Routing Ownership Registry

/// Mirrors installed Codex controller `(runID, controllerID, generation)` by session identity so
/// `MCPBootstrapLease`'s synchronous `@MainActor` `routingStateOwner` fence can verify ownership
/// without touching `@AgentSessionActor` properties synchronously from the main actor.
enum W25CodexControllerOwnershipRegistry {
    private struct Entry {
        let runID: UUID?
        let controllerID: ObjectIdentifier
        let generation: UUID
    }

    private static let storage = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: Entry]())

    static func recordControllerInstalled(
        sessionKey: ObjectIdentifier,
        runID: UUID?,
        controllerID: ObjectIdentifier,
        generation: UUID
    ) {
        storage.withLock {
            $0[sessionKey] = Entry(runID: runID, controllerID: controllerID, generation: generation)
        }
    }

    static func recordControllerCleared(sessionKey: ObjectIdentifier) {
        storage.withLock { _ = $0.removeValue(forKey: sessionKey) }
    }

    static func ownsRoutingState(
        sessionKey: ObjectIdentifier,
        runID: UUID,
        startupControllerID: ObjectIdentifier?,
        startupControllerGeneration: UUID
    ) -> Bool {
        storage.withLock { entries in
            guard let entry = entries[sessionKey], entry.runID == runID else { return true }
            return entry.generation == startupControllerGeneration
                && entry.controllerID == startupControllerID
        }
    }
}

// MARK: - Lock-Backed Standalone Oracle Reservation Mirror

/// Lock-backed mirror of active standalone Oracle background chat reservations so synchronous
/// `@MainActor` Chat/UI guards can check whether a standalone chat is reserved without hopping
/// synchronously to `@AgentSessionActor`.
enum W25OracleSingleReservationMirror {
    private static let counts = OSAllocatedUnfairLock(initialState: [UUID: Int]())

    static func reserve(_ chatID: UUID) {
        counts.withLock { $0[chatID, default: 0] += 1 }
    }

    static func release(_ chatID: UUID) {
        counts.withLock { map in
            guard let count = map[chatID] else { return }
            if count <= 1 {
                map.removeValue(forKey: chatID)
            } else {
                map[chatID] = count - 1
            }
        }
    }

    static func isReserved(_ chatID: UUID) -> Bool {
        counts.withLock { ($0[chatID] ?? 0) > 0 }
    }
}

// MARK: - Session-Actor Workspace Migration & Creation Validation Helpers

extension LegacyWorkspaceSessionMigration {
    /// A background writer in another scope is invisible to the selected tab's local session map.
    ///
    /// Lives in `Features/AgentMode/Runtime/` so it moves onto `@AgentSessionActor` alongside
    /// `AgentSessionRuntimeStore.Scope` and `AgentTabSession` at the W4 switch.
    @AgentSessionActor
    static func permitsRestore(
        tabID: UUID, sessionID: UUID, workspaceID: UUID, in scope: AgentSessionRuntimeStore.Scope
    ) -> Bool {
        guard !scope.isRetiring, !scope.isAwaitingWorkspaceAdoption else { return false }
        switch scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspaceID) {
        case .unavailable(.absent):
            return scope.sessions[tabID] == nil
        case let .unique(writer):
            let live = writer.session
            return writer.scope === scope && scope.sessions[tabID] === live && scope.permitsBinding(sessionID, on: live)
                && !live.isDirty && !live.runState.isActive
                && !live.qualifiedRestorationReadiness.isCreating && !live.qualifiedRestorationReadiness.isAuthoritative
        case .conflicting, .unavailable:
            return false
        }
    }
}

@AgentSessionActor
enum W25HostCreationValidation {
    static func matchesConfiguredCreation(
        writer: AgentSessionRuntimeStore.Writer,
        workspaceID: UUID,
        sessionID: UUID,
        tabID: UUID
    ) -> Bool {
        writer.isCurrent
            && writer.identity.workspaceID == workspaceID
            && writer.identity.sessionID == sessionID
            && writer.session.tabID == tabID
            && writer.session.qualifiedRestorationReadiness == .authoritative(writer.restoration, .freshBindingDurablyCreated)
    }
}
