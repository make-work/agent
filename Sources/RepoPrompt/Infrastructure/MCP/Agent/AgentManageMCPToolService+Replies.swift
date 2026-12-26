import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptShared

/// W4 `@AgentSessionActor` flip target — session-domain summary, stop, and cleanup helpers.
@AgentSessionActor
extension AgentManageMCPToolService {
    /// `savedParentID` stands in until a chat that is still loading knows its own parent.
    static func summary(_ writer: AgentSessionRuntimeStore.Writer, savedParentID: UUID? = nil) -> [String: Value] {
        let session = writer.session
        return summary(
            session, id: writer.identity.sessionID, name: AgentMCPCanonicalSessionResolver.displayName(for: writer),
            parentSessionID: session.hasLoadedPersistedState ? session.parentSessionID : savedParentID
        )
    }

    static func summary(_ session: AgentTabSession, id: UUID?, name: String, parentSessionID: UUID?) -> [String: Value] {
        AgentManageSessionSummary.object(
            sessionID: id,
            name: name,
            lastModified: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            isLive: true,
            parentSessionID: parentSessionID,
            isMCPOriginated: session.isMCPOriginated,
            modelParameterSelections: session.acpModelParameterSelections
        )
    }

    static func stopReply(_ session: AgentTabSession, id: UUID, name: String, wasActive: Bool) -> Value {
        var summary = AgentManageSessionSummary.object(
            sessionID: id,
            name: name,
            lastModified: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            isLive: true,
            modelParameterSelections: session.acpModelParameterSelections
        )
        summary["stop_requested"] = .bool(wasActive)
        return .object(summary)
    }

    /// Ends the chat's run, if one is active.
    static func stop(_ writer: AgentSessionRuntimeStore.Writer, session: AgentTabSession) async -> Value {
        let wasActive = session.runState.isActive
        if wasActive {
            await writer.scope.execution?.cancelRun(
                tabID: session.tabID,
                session: session,
                completion: .terminalPublished,
                origin: .explicitStop
            )
            await Task.yield()
        }
        return stopReply(
            session, id: writer.identity.sessionID, name: AgentMCPCanonicalSessionResolver.displayName(for: writer), wasActive: wasActive
        )
    }

    static func writerBlocksCleanup(_ writer: AgentSessionRuntimeStore.Writer?) -> Bool {
        guard let writer else { return false }
        // A dedicated or detached-retained host still owns its control and workspace resources after its run ends.
        // The window cleanup path cannot settle that owner; wait for its normal drain or handoff.
        return hasUnfinishedWork(writer)
            || writer.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID == writer.identity.sessionID
            || writer.hasDetachedCanonicalHost
    }

    static func hasUnfinishedWork(_ writer: AgentSessionRuntimeStore.Writer) -> Bool {
        writer.session.blocksOwnedSubagentCleanup
            || writer.session.selfCompactState.blocksOverseerDelivery
            || writer.scope.linkExecution?.hasPendingSelfCompactEffects(for: writer.session) == true
    }

    static func cleanupWriter(
        _ id: UUID, workspaceID: UUID
    ) throws -> AgentSessionRuntimeStore.Writer? {
        let store = AgentSessionRuntimeStore.shared
        guard !store.hasRetiringWriter(sessionID: id) else { throw AgentSessionDestructiveCommitRefused() }
        switch store.resolveWriter(workspaceID: workspaceID, sessionID: id) {
        case let .unique(writer): return writer
        case .unavailable(.absent): return nil
        case .conflicting, .unavailable: throw AgentSessionDestructiveCommitRefused()
        }
    }

    static func beginCleanup(
        _ id: UUID,
        in workspace: WorkspaceModel,
        saved: AgentSession?,
        origin: AgentSessionDeletionOrigin
    ) async throws -> AgentSessionDeletionRegistry.AttemptToken {
        let tabs = (workspace.composeTabs + workspace.stashedTabs.map(\.tab)).filter { $0.activeAgentSessionID == id }.map(\.id)
        for tab in tabs {
            if try await hasSavedInput(tab, in: workspace) { throw CleanupAuthorityFailure(subreason: "unsent_input") }
        }
        // Checking the composer and detaching it via deletionStatus share a single session-actor turn.
        let session = try cleanupWriter(id, workspaceID: workspace.id)?.session
        guard session?.holdsUnsentInput != true,
              session?.hasLoadedPersistedState == true || saved?.pendingComposerQueueRecovery?.isEmpty != false,
              !tabs.contains(where: { AgentUnsentTextStore.shared.hasRecordedInput(for: $0, in: workspace.id) })
        else { throw CleanupAuthorityFailure(subreason: "unsent_input") }
        return try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: id, origin: origin)
    }

    static func hasSavedInput(_ tabID: UUID, in workspace: WorkspaceModel) async throws -> Bool {
        try await AgentUnsentTextStore.shared.hasInput(for: tabID, in: workspace.id) {
            workspace.isEphemeral ? nil : WorkspaceSessionLocation(workspace, root: AgentSessionDataService.defaultWorkspaceRootURL())
        }
    }
}

/// The parts of `agent_manage` that don't depend on where a chat is open.
extension AgentManageMCPToolService {
    nonisolated static func unsupported(_ op: String) -> MCPError {
        .invalidParams("Unsupported agent_manage op '\(op)'. Use list_agents, list_sessions, get_log, extract_handoff, create_session, resume_session, stop_session, cleanup_sessions, list_pinned_sessions, set_session_pin, reorder_pinned_sessions, or list_workflows.")
    }

    nonisolated static func notFound(_ reference: String) -> MCPError {
        .invalidParams("Session '\(reference)' was not found in the active workspace.")
    }

    // MARK: Lists

    /// The sessions the caller asked for, newest first.
    nonisolated static func matching(_ sessions: [[String: Value]], args: [String: Value]) -> [[String: Value]] {
        let agentFilter = AgentMCPToolHelpers.normalizedString(args["agent"])?.lowercased()
        let stateFilter = AgentMCPToolHelpers.normalizedString(args["state"])
        return sessions.filter { object in
            let agentObject = object["agent"]?.objectValue
            let agent = (
                agentObject?["id"]?.stringValue
                    ?? agentObject?["name"]?.stringValue
                    ?? object["agent"]?.stringValue
                    ?? ""
            ).lowercased()
            if let agentFilter, agent != agentFilter { return false }
            if let stateFilter, !AgentManageSessionSummary.matchesState(object: object, filter: stateFilter) { return false }
            return true
        }
        .sorted {
            let lhs = $0["last_modified"]?.stringValue ?? ""
            let rhs = $1["last_modified"]?.stringValue ?? ""
            return lhs > rhs
        }
    }

    nonisolated static func summary(_ meta: AgentSessionMeta) -> [String: Value] {
        AgentManageSessionSummary.object(
            sessionID: meta.id,
            name: meta.name,
            lastModified: meta.lastModified,
            itemCount: meta.itemCount,
            agentRaw: meta.agentKind,
            modelRaw: meta.agentModel,
            stateRaw: meta.lastRunState,
            isLive: false,
            parentSessionID: meta.parentSessionID,
            isMCPOriginated: meta.isMCPOriginated,
            modelParameterSelections: meta.acpModelParameterSelections
        )
    }

    nonisolated static func notLive(_ reference: String) -> MCPError {
        .invalidParams("Session '\(reference)' is not currently live and cannot be stopped.")
    }

    nonisolated static func listWorkflows(
        _ catalog: [AgentWorkflowDefinition],
        routeToolSupport: MCPRouteToolSupport = MCPIndependentHostCapabilities.independentRouteToolSupport,
        sessionPolicy: AgentWorkflowAvailability.SessionPolicy = .init(),
        disabledToolNames: Set<String>
    ) -> Value {
        let enabled = ServerNetworkManager.shared.toolsGloballyEnabled
        let workflows = catalog.filter {
            AgentWorkflowAvailability.evaluate(
                $0.builtInWorkflow,
                routeToolSupport: routeToolSupport, sessionPolicy: sessionPolicy,
                disabledToolNames: disabledToolNames,
                isMCPEnabled: enabled
            ) == .available
        }.map { workflow in
            Value.object([
                "id": .string(workflow.id),
                "name": .string(workflow.displayName),
                "source": .string(workflow.isBuiltIn ? "built_in" : "custom"),
                "icon": .string(workflow.iconName),
                "description": workflow.descriptionText.map(Value.string) ?? .null,
                "tooltip": workflow.tooltipText.map(Value.string) ?? .null
            ])
        }
        return .object([
            "workflows": .array(workflows)
        ])
    }

    /// Resolves agent, model, and reasoning effort from pre-resolved selection + raw args.
    nonisolated static func resolvedModelAndEffort(
        agentRaw: String?,
        modelRaw: String?,
        args: [String: Value]
    ) -> (agent: String?, model: String?, effort: String?) {
        if let explicitEffort = AgentMCPToolHelpers.normalizedString(args["reasoning_effort"]) {
            return (agentRaw, modelRaw, explicitEffort)
        }
        guard let modelRaw, !modelRaw.isEmpty else { return (agentRaw, modelRaw, nil) }
        if let effort = CodexModelSpecifier(raw: modelRaw).reasoningEffort {
            return (agentRaw, modelRaw, effort.rawValue)
        }
        if let effort = ClaudeModelSpecifier(raw: modelRaw).explicitEffortLevel {
            return (agentRaw, modelRaw, effort.rawValue)
        }
        return (agentRaw, modelRaw, nil)
    }

    // MARK: Transcripts

    nonisolated static func savedChat(
        _ saved: AgentSession, tabName: String?, modelName: (_ raw: String, _ agent: AgentProviderKind) -> String
    ) -> HandoffSessionInfo {
        let agent = saved.agentKind.flatMap { AgentProviderKind(rawValue: $0) }
        let trimmed = saved.agentModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = trimmed?.isEmpty == false ? trimmed : nil
        return HandoffSessionInfo(
            sessionID: saved.id,
            parentSessionID: saved.parentSessionID,
            name: saved.name,
            transcript: saved.transcript ?? .empty,
            sourceTabID: nil,
            sourceTabName: tabName ?? saved.name,
            sourceAgentName: agent?.displayName ?? saved.agentKind?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Agent",
            sourceModelName: agent.map { modelName(model ?? AgentModel.defaultModel.rawValue, $0) } ?? model ?? "unknown model",
            isLive: false
        )
    }

    nonisolated static func logReply(_ chat: HandoffSessionInfo, args: [String: Value]) -> Value {
        let offset = max(0, args["offset"]?.intValue ?? 0)
        let limit = max(1, args["limit"]?.intValue ?? 20)
        let turns = Array(chat.transcript.turns.dropFirst(offset).prefix(limit))
        let transcript = AgentTranscript(
            version: chat.transcript.version,
            turns: turns,
            nextSequenceIndex: chat.transcript.nextSequenceIndex,
            compactionFrontier: nil
        )
        var result: [String: Value] = [
            "session_id": .string(chat.sessionID.uuidString),
            "turn_offset": .int(offset),
            "turn_limit": .int(limit),
            "returned_turn_count": .int(turns.count),
            "total_turns": .int(chat.transcript.turns.count),
            "transcript_xml": .string(AgentTranscriptIO.buildSpartanLogXML(from: transcript))
        ]
        if !chat.name.isEmpty { result["name"] = .string(chat.name) }
        return .object(result)
    }

    struct HandoffRequest {
        let includesFiles: Bool
        let outputPath: String?
        let inline: Bool
        let overwrite: Bool
        let maxTranscriptItems: Int
        let maxToolArgsCharacters: Int
        let cutoff: UUID?

        init(_ args: [String: Value]) throws {
            includesFiles = try AgentManageMCPToolService.parseBool(args["include_file_contents"], name: "include_file_contents", defaultValue: false)
            outputPath = try AgentHandoffOutputFile.pathArgument(args["output_path"])
            inline = try AgentManageMCPToolService.parseBool(args["inline"], name: "inline", defaultValue: outputPath == nil)
            overwrite = try AgentManageMCPToolService.parseBool(args["overwrite"], name: "overwrite", defaultValue: true)
            maxTranscriptItems = try AgentManageMCPToolService.clampedInt(
                args["max_transcript_items"], name: "max_transcript_items", defaultValue: 200, minValue: 1, maxValue: 1000
            )
            maxToolArgsCharacters = try AgentManageMCPToolService.clampedInt(
                args["max_tool_args_characters"], name: "max_tool_args_characters", defaultValue: 2000, minValue: 0, maxValue: 20000
            )
            cutoff = try AgentMCPToolHelpers.normalizedString(args["up_to_item_id"]).map {
                guard let id = UUID(uuidString: $0) else { throw MCPError.invalidParams("up_to_item_id must be a valid UUID.") }
                return id
            }
        }
    }

    /// `files` returns the contents of the files selected in the chat's tab.
    nonisolated static func handoffReply(
        _ chat: HandoffSessionInfo, _ request: HandoffRequest, files: (_ tabID: UUID) async throws -> String
    ) async throws -> Value {
        if let cutoff = request.cutoff, !AgentTranscriptIO.isValidHandoffExportCutoffRowID(cutoff, in: chat.transcript) {
            throw MCPError.invalidParams("up_to_item_id was not found in the session transcript.")
        }
        var block: String?
        if request.includesFiles {
            guard chat.isLive, let tabID = chat.sourceTabID else {
                throw MCPError.invalidParams("include_file_contents is only available for a live Agent Mode session; persisted sessions can export transcript-only handoff payloads.")
            }
            let contents = try await files(tabID)
            if !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { block = contents }
        }
        let deliveryID = UUID().uuidString
        let handoffXML = AgentModeViewModel.composeSessionHandoffPayload(
            sourceTabName: chat.sourceTabName,
            sourceAgentName: chat.sourceAgentName,
            sourceModelName: chat.sourceModelName,
            fileContentsBlock: block,
            transcriptXML: AgentTranscriptIO.buildForkTranscriptXML(
                from: chat.transcript,
                upToRowID: request.cutoff,
                maxTranscriptItems: request.maxTranscriptItems,
                maxToolArgsCharacters: request.maxToolArgsCharacters
            ),
            deliveryID: deliveryID
        )
        var result: [String: Value] = [
            "session_id": .string(chat.sessionID.uuidString),
            "name": .string(chat.name),
            "content_kind": .string("forked_session"),
            "source": .string(chat.isLive ? "live" : "persisted"),
            "source_tab_name": .string(chat.sourceTabName),
            "delivery_id": .string(deliveryID),
            "included_file_contents": .bool(block != nil),
            "file_contents_status": .string(request.includesFiles ? (block == nil ? "empty_selection" : "included") : "not_requested"),
            "inline": .bool(request.inline),
            "bytes": .int(handoffXML.utf8.count),
            "max_transcript_items": .int(request.maxTranscriptItems),
            "max_tool_args_characters": .int(request.maxToolArgsCharacters)
        ]
        if let cutoff = request.cutoff { result["up_to_item_id"] = .string(cutoff.uuidString) }
        if request.inline { result["handoff_xml"] = .string(handoffXML) }
        if let outputPath = request.outputPath {
            let written = try await AgentHandoffOutputFile.write(
                handoffXML,
                to: outputPath,
                overwrite: request.overwrite,
                homeDirectory: FileManager.default.homeDirectoryForCurrentUser
            )
            result["output_path"] = .string(written.path)
            result["bytes_written"] = .int(written.bytes)
        }
        return .object(result)
    }

    // MARK: Pinned chats

    struct PinnedChat {
        let sessionID: UUID
        let tabID: UUID
        let title: String
    }

    nonisolated static func pinnedChats(_ rows: [AgentModeViewModel.SidebarSession]) -> [PinnedChat] {
        rows.compactMap { row in
            guard row.isPinned, let sessionID = row.sessionID else { return nil }
            return .init(sessionID: sessionID, tabID: row.tabID, title: row.title)
        }
    }

    nonisolated static func pinnedReply(_ chats: [PinnedChat], in workspaceID: UUID, tabs: [ComposeTabState]) -> Value {
        let orders = Dictionary(tabs.map { ($0.id, $0.pinnedOrder) }, uniquingKeysWith: { first, _ in first })
        return .object([
            "workspace_id": .string(workspaceID.uuidString),
            "session_ids": .array(chats.map { .string($0.sessionID.uuidString) }),
            "sessions": .array(chats.map { chat in
                .object([
                    "session_id": .string(chat.sessionID.uuidString),
                    "tab_id": .string(chat.tabID.uuidString),
                    "name": .string(chat.title),
                    "pinned_order": orders[chat.tabID].flatMap(\.self).map(Value.int) ?? .null
                ])
            })
        ])
    }

    struct PinOrderRequest {
        let expected: [UUID]
        let desired: [UUID]

        init(_ args: [String: Value]) throws {
            expected = try AgentManageMCPToolService.parseSessionIDs(args["expected_session_ids"], name: "expected_session_ids")
            desired = try AgentManageMCPToolService.parseSessionIDs(args["session_ids"], name: "session_ids")
            guard Set(expected) == Set(desired) else {
                throw MCPError.invalidParams("session_ids must contain exactly the expected pinned sessions.")
            }
        }

        /// The tabs in their new order. Refuses when someone else has changed the pins since the
        /// caller read them. `pinned` lists the pinned chats of some tabs in the order shown.
        func tabs(in current: [ComposeTabState], pinned: ([ComposeTabState]) -> [PinnedChat]) throws -> [UUID] {
            let chats = pinned(current)
            guard chats.map(\.sessionID) == expected else {
                throw MCPError.invalidParams("Pinned session order changed; call list_pinned_sessions and retry with its current order.")
            }
            let tabIDs = Dictionary(chats.map { ($0.sessionID, $0.tabID) }, uniquingKeysWith: { first, _ in first })
            guard tabIDs.count == chats.count else { throw MCPError.invalidParams("Pinned sessions contain duplicate identities.") }
            let ordered = desired.compactMap { tabIDs[$0] }
            let ranks = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element, $0.offset) })
            let preview = current.map { tab -> ComposeTabState in
                var tab = tab
                if let rank = ranks[tab.id] { tab.pinnedOrder = rank }
                return tab
            }
            guard pinned(preview).map(\.sessionID) == desired else {
                throw MCPError.invalidParams("Thread grouping prevents the requested pinned order from being displayed.")
            }
            return ordered
        }

        func reply(_ workspaceID: UUID) -> Value {
            .object([
                "workspace_id": .string(workspaceID.uuidString),
                "session_ids": .array(desired.map { .string($0.uuidString) })
            ])
        }
    }

    // MARK: Arguments

    nonisolated static func parseSessionIDs(_ value: Value?, name: String) throws -> [UUID] {
        guard let values = value?.arrayValue else {
            throw MCPError.invalidParams("\(name) must be an array of session UUIDs.")
        }
        var ids: [UUID] = []
        var seen = Set<UUID>()
        for item in values {
            guard let raw = item.stringValue,
                  let id = UUID(uuidString: raw),
                  seen.insert(id).inserted
            else {
                throw MCPError.invalidParams("\(name) must contain unique session UUIDs.")
            }
            ids.append(id)
        }
        return ids
    }

    /// The chats to delete, named one by one.
    nonisolated static func cleanupSessionIDs(_ args: [String: Value]) throws -> [UUID] {
        guard let sessionIDValues = args["session_ids"]?.arrayValue, !sessionIDValues.isEmpty else {
            throw MCPError.invalidParams("cleanup_sessions requires a non-empty `session_ids` array of session UUIDs to delete.")
        }
        guard sessionIDValues.count <= maxCleanupSessionIDs else {
            throw MCPError.invalidParams(
                "cleanup_sessions accepts at most \(maxCleanupSessionIDs) session_ids per call; received \(sessionIDValues.count). Split the request into bounded batches."
            )
        }
        var firstIndexBySessionID: [UUID: Int] = [:]
        var requestedIDs: [UUID] = []
        requestedIDs.reserveCapacity(sessionIDValues.count)
        for (index, value) in sessionIDValues.enumerated() {
            guard let raw = value.stringValue else {
                throw MCPError.invalidParams(
                    "cleanup_sessions session_ids[\(index)] must be a UUID string; received a non-string value."
                )
            }
            guard let sessionID = UUID(uuidString: raw) else {
                let preview = String(raw.prefix(64)).debugDescription + (raw.count > 64 ? "…" : "")
                throw MCPError.invalidParams(
                    "cleanup_sessions session_ids[\(index)] has invalid UUID value \(preview)."
                )
            }
            if let firstIndex = firstIndexBySessionID[sessionID] {
                throw MCPError.invalidParams(
                    "cleanup_sessions session_ids[\(index)] duplicates UUID \(sessionID.uuidString) from index \(firstIndex)."
                )
            }
            firstIndexBySessionID[sessionID] = index
            requestedIDs.append(sessionID)
        }
        return requestedIDs
    }

    nonisolated static func cleanupSubagentsRequest(_ args: [String: Value]) throws -> (action: String, limit: Int) {
        guard Set(args.keys).isSubset(of: ["op", "action", "limit"]),
              let action = args["action"]?.stringValue, action == "delete" || action == "archive",
              args["limit"] == nil || args["limit"]?.intValue != nil,
              (1 ... maxCleanupSessionIDs).contains(args["limit"]?.intValue ?? 100)
        else { throw MCPError.invalidParams("cleanup_subagents requires action delete or archive and accepts only limit 1–256.") }
        return (action, args["limit"]?.intValue ?? 100)
    }

    /// Only an Agent has sub-agents of its own.
    nonisolated static var needsAgentSession: MCPError {
        .invalidParams("cleanup_subagents requires an active routed Agent Mode session.")
    }

    nonisolated static func parseBool(_ value: Value?, name: String, defaultValue: Bool) throws -> Bool {
        guard let value else { return defaultValue }
        guard let parsed = AgentMCPToolHelpers.parseBool(value) else {
            throw MCPError.invalidParams("\(name) must be a boolean value.")
        }
        return parsed
    }

    nonisolated static func clampedInt(
        _ value: Value?,
        name: String,
        defaultValue: Int,
        minValue: Int,
        maxValue: Int
    ) throws -> Int {
        guard let value else { return defaultValue }
        let parsed: Int? = switch value {
        case let .int(intValue):
            intValue
        case let .double(doubleValue):
            // Reached before target authorization, so a bad literal from any caller must clamp
            // rather than trap: out-of-`Int`-range JSON numerals decode as `.double`.
            AgentMCPToolHelpers.saturatingInt(fromDouble: doubleValue)
        case let .string(stringValue):
            Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            nil
        }
        guard let parsed else {
            throw MCPError.invalidParams("\(name) must be an integer.")
        }
        return min(max(parsed, minValue), maxValue)
    }
}
